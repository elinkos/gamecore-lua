-- kernel/multi/net_sync.lua -- 可选挂载的多人/MMOARPG 客户端联网同步能力模块。
-- 特点：
--   1. 不把内核变成服务端，也不绑定具体网络引擎接口或协议栈（宿主只需传入传输端口对象）；
--   2. 提供确定性输入预测环形缓冲与权威回执重演纠偏（reconcile_position）；
--   3. 提供远端实体快照时间轴插值缓冲与有界外推（sample_entity + prune_entities）；
--   4. 提供轮询驱动事件分发（net_packet / net_channel_<id>），且不在本地单机存档保存联网瞬态状态；
--   5. 内置纯内存延迟/丢包回环桩（new_loopback_pair），便于无服务端条件下离线回归测试。

local util = require("kernel.util")
local session_state = require("kernel.multi.session_state")

local CAP_NAME = "net_sync"
local DEFAULT_INTERP_DELAY = 0.10
local DEFAULT_MAX_EXTRAP = 0.15
local DEFAULT_MAX_SNAPSHOTS = 32
local DEFAULT_MAX_PENDING_INPUTS = 256
local TWO_PI = math.pi * 2

local M = {}

local function is_finite(n)
    return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end

local function is_finite_int(n)
    return is_finite(n) and math.floor(n) == n
end

local function clamp(x, lo, hi)
    if x < lo then return lo end
    if x > hi then return hi end
    return x
end

local function lerp_angle(a, b, t)
    local diff = (b - a) % TWO_PI
    if diff > math.pi then
        diff = diff - TWO_PI
    elseif diff < -math.pi then
        diff = diff + TWO_PI
    end
    return a + diff * clamp(t, 0, 1)
end

local function validate_vec3(v, label)
    if type(v) ~= "table" or not is_finite(v.x) or not is_finite(v.y) then
        util.fail("invalid_argument", label .. " 需要含有限数 x, y（可选 z）。")
    end
    local z = v.z == nil and 0 or v.z
    if not is_finite(z) then
        util.fail("invalid_argument", label .. ".z 必须是有限数。")
    end
    return v.x, v.y, z
end

local function normalize_transport_opts(opts)
    local now_fn = opts and opts.now_fn or nil
    local rand_fn = opts and opts.rand_fn or nil
    local latency = opts and opts.one_way_latency or 0
    local drop_rate = opts and opts.unreliable_drop_rate or 0
    if now_fn ~= nil and type(now_fn) ~= "function" then
        util.fail("invalid_argument", "loopback now_fn 必须是函数。")
    end
    if rand_fn ~= nil and type(rand_fn) ~= "function" then
        util.fail("invalid_argument", "loopback rand_fn 必须是函数。")
    end
    if not is_finite(latency) or latency < 0 then
        util.fail("invalid_argument", "loopback one_way_latency 必须是非负有限数。")
    end
    if not is_finite(drop_rate) or drop_rate < 0 or drop_rate >= 1 then
        util.fail("invalid_argument", "loopback unreliable_drop_rate 必须在 [0, 1) 范围内。")
    end
    return now_fn, rand_fn, latency, drop_rate
end

--- 创建互相连通的一对纯内存回环传输桩（client, server），用于无服务端全自动测试。
function M.new_loopback_pair(opts)
    local now_fn, rand_fn, latency, drop_rate = normalize_transport_opts(opts)
    local clock_t = 0
    local rand_state = 13579
    local function get_now()
        if now_fn ~= nil then
            return now_fn()
        end
        return clock_t
    end
    local function next_rand01()
        if rand_fn ~= nil then
            return rand_fn()
        end
        rand_state = (rand_state * 1103515245 + 12345) % 2147483648
        return rand_state / 2147483648
    end

    local function make_endpoint()
        local ep = {
            _state = "disconnected",
            _endpoint = nil,
            _inbox = {},
            _peer = nil,
            _latency = latency,
        }
        function ep.state() return ep._state end
        function ep.endpoint() return ep._endpoint end
        function ep.rtt()
            local peer_lat = ep._peer and ep._peer._latency or ep._latency
            return ep._latency + peer_lat
        end
        function ep.connect(first, second)
            local addr = (first == ep) and second or first
            if not util.is_nonempty_string(addr) then
                util.fail("invalid_argument", "loopback connect 需要非空 endpoint。")
            end
            ep._endpoint = addr
            ep._state = "connected"
            if ep._peer ~= nil and ep._peer._state == "disconnected" then
                ep._peer._endpoint = addr
                ep._peer._state = "connected"
            end
        end
        function ep.disconnect()
            ep._state = "disconnected"
            ep._inbox = {}
        end
        function ep.send(first, second, third, fourth)
            local ch, payload, reliable
            if first == ep then
                ch, payload, reliable = second, third, fourth
            else
                ch, payload, reliable = first, second, third
            end
            if ep._state ~= "connected" or ep._peer == nil or ep._peer._state ~= "connected" then
                return false
            end
            if not reliable and drop_rate > 0 then
                if next_rand01() < drop_rate then
                    return true
                end
            end
            local copy = type(payload) == "table" and util.deepcopy(payload) or payload
            ep._peer._inbox[#ep._peer._inbox + 1] = {
                deliver_at = get_now() + ep._latency,
                channel = ch,
                reliable = reliable == true,
                payload = copy,
            }
            return true
        end
        function ep.poll(first, second)
            local out = (first == ep) and second or first
            out = out or {}
            if ep._state ~= "connected" or #ep._inbox == 0 then
                return out
            end
            local t = get_now()
            local remaining = {}
            for i = 1, #ep._inbox do
                local item = ep._inbox[i]
                if item.deliver_at <= t then
                    out[#out + 1] = {
                        channel = item.channel,
                        reliable = item.reliable,
                        payload = item.payload,
                    }
                else
                    remaining[#remaining + 1] = item
                end
            end
            ep._inbox = remaining
            return out
        end
        return ep
    end

    local client = make_endpoint()
    local server = make_endpoint()
    client._peer = server
    server._peer = client

    local controller = {
        advance_time = function(dt)
            if not is_finite(dt) or dt < 0 then
                util.fail("invalid_argument", "loopback advance_time 需要非负有限数。")
            end
            clock_t = clock_t + dt
            return clock_t
        end,
    }
    return client, server, controller
end

local function normalize_def_options(options)
    local interp_delay = DEFAULT_INTERP_DELAY
    local max_extrap = DEFAULT_MAX_EXTRAP
    local max_snaps = DEFAULT_MAX_SNAPSHOTS
    local max_inputs = DEFAULT_MAX_PENDING_INPUTS
    local transport = nil

    if options ~= nil then
        if type(options) ~= "table" then
            util.fail("invalid_argument", "net_sync.def 需要 options 表或 nil。")
        end
        local allowed = {
            interpolation_delay = true,
            max_extrapolation = true,
            max_snapshots_per_entity = true,
            max_pending_inputs = true,
            transport = true,
        }
        for k in pairs(options) do
            if not allowed[k] then
                util.fail("invalid_argument", "net_sync.def 含未知键：" .. tostring(k))
            end
        end
        if options.interpolation_delay ~= nil then
            if not is_finite(options.interpolation_delay) or options.interpolation_delay < 0 then
                util.fail("invalid_argument", "net_sync.interpolation_delay 必须是非负有限数。")
            end
            interp_delay = options.interpolation_delay
        end
        if options.max_extrapolation ~= nil then
            if not is_finite(options.max_extrapolation) or options.max_extrapolation < 0 then
                util.fail("invalid_argument", "net_sync.max_extrapolation 必须是非负有限数。")
            end
            max_extrap = options.max_extrapolation
        end
        if options.max_snapshots_per_entity ~= nil then
            if not is_finite_int(options.max_snapshots_per_entity) or options.max_snapshots_per_entity < 2 then
                util.fail("invalid_argument", "net_sync.max_snapshots_per_entity 必须是 >=2 的整数。")
            end
            max_snaps = options.max_snapshots_per_entity
        end
        if options.max_pending_inputs ~= nil then
            if not is_finite_int(options.max_pending_inputs) or options.max_pending_inputs < 1 then
                util.fail("invalid_argument", "net_sync.max_pending_inputs 必须是 >=1 的整数。")
            end
            max_inputs = options.max_pending_inputs
        end
        if options.transport ~= nil then
            if type(options.transport) ~= "table" or type(options.transport.send) ~= "function" or type(options.transport.poll) ~= "function" then
                util.fail("invalid_argument", "net_sync.transport 必须提供 send 与 poll 方法。")
            end
            transport = options.transport
        end
    end

    return {
        interpolation_delay = interp_delay,
        max_extrapolation = max_extrap,
        max_snapshots_per_entity = max_snaps,
        max_pending_inputs = max_inputs,
        transport = transport,
    }
end

local function call_port(port, fn_name, ...)
    if port == nil then
        return nil
    end
    local fn = port[fn_name]
    if type(fn) ~= "function" then
        return nil
    end
    return fn(port, ...)
end

local setup

function M.def(options)
    local opts = normalize_def_options(options)
    return {
        name = CAP_NAME,
        version = 1,
        requires = {},
        setup = function(ctx)
            return setup(ctx, opts)
        end,
    }
end

setup = function(ctx, opts)
    util.expect(util.is_table(ctx) and util.is_table(ctx.state), "net_sync setup 需要 ctx.state。")
    local session = ctx.state
    local sec = session_state.section_data(session, CAP_NAME)
    for k in pairs(sec) do sec[k] = nil end

    local active_transport = opts.transport
    local local_time = 0
    local server_offset = 0
    local next_input_seq = 0
    local last_acked_seq = 0
    local pending_ring = {}
    local pending_head = 1
    local pending_count = 0
    local pending_cap = opts.max_pending_inputs
    local entity_snapshots = {}
    local poll_scratch = {}
    local dispatch_scratch = {}
    local pump_depth = 0
    local channel_handlers = {}
    local next_handler_token = 1

    local function reset_pending()
        for i = 1, pending_cap do
            pending_ring[i] = nil
        end
        pending_head = 1
        pending_count = 0
    end

    local handle = {}

    local function arg1(a, b)
        if a == handle then return b end
        return a
    end
    local function arg2(a, b, c)
        if a == handle then return b, c end
        return a, b
    end
    local function arg3(a, b, c, d)
        if a == handle then return b, c, d end
        return a, b, c
    end

    function handle.bind_transport(first, second)
        local port = arg1(first, second)
        if port ~= nil and (type(port) ~= "table" or type(port.send) ~= "function" or type(port.poll) ~= "function") then
            util.fail("invalid_argument", "net_sync:bind_transport 需要含 send/poll 的端口表或 nil。")
        end
        local prev = active_transport
        active_transport = port
        if prev ~= nil and prev ~= port then
            call_port(prev, "disconnect", "rebind")
        end
        entity_snapshots = {}
        reset_pending()
        for i = #poll_scratch, 1, -1 do poll_scratch[i] = nil end
        local_time = 0
        server_offset = 0
        next_input_seq = 0
        last_acked_seq = 0
    end

    function handle.connect(first, second)
        local endpoint = arg1(first, second)
        if active_transport == nil then
            util.fail("invalid_argument", "net_sync 当前未绑定传输端口。")
        end
        return call_port(active_transport, "connect", endpoint)
    end

    function handle.disconnect(first, second)
        local reason = arg1(first, second)
        entity_snapshots = {}
        reset_pending()
        for i = #poll_scratch, 1, -1 do poll_scratch[i] = nil end
        local_time = 0
        server_offset = 0
        next_input_seq = 0
        last_acked_seq = 0
        if active_transport ~= nil then
            call_port(active_transport, "disconnect", reason)
        end
    end

    function handle.clear()
        entity_snapshots = {}
        reset_pending()
        for i = #poll_scratch, 1, -1 do poll_scratch[i] = nil end
    end

    function handle.last_acked_seq()
        return last_acked_seq
    end

    function handle.remove_entity(first, second)
        local entity_id = arg1(first, second)
        if entity_snapshots[entity_id] == nil then
            return false
        end
        entity_snapshots[entity_id] = nil
        return true
    end

    function handle.register_channel_handler(first, second, third)
        local channel, fn = arg2(first, second, third)
        util.expect(channel ~= nil and channel == channel and type(fn) == "function",
            "net_sync:register_channel_handler 需要非 NaN 的 (channel, function)。")
        local bucket = channel_handlers[channel]
        if bucket == nil then
            bucket = { entries = {}, snap = nil, dirty = true }
            channel_handlers[channel] = bucket
        end
        local token = next_handler_token
        next_handler_token = next_handler_token + 1
        bucket.entries[#bucket.entries + 1] = { token = token, fn = fn }
        bucket.dirty = true
        local active = true
        return function()
            if not active then
                return false
            end
            active = false
            local cur = channel_handlers[channel]
            if cur == nil then
                return false
            end
            local entries = cur.entries
            for i = #entries, 1, -1 do
                if entries[i].token == token then
                    table.remove(entries, i)
                    cur.dirty = true
                    if #entries == 0 then
                        channel_handlers[channel] = nil
                    end
                    return true
                end
            end
            return false
        end
    end

    function handle.state()
        if active_transport == nil or type(active_transport.state) ~= "function" then
            return "disconnected"
        end
        return active_transport:state()
    end

    function handle.rtt()
        if active_transport == nil or type(active_transport.rtt) ~= "function" then
            return 0
        end
        return active_transport:rtt()
    end

    function handle.send(first, second, third, fourth)
        local channel, payload, reliable = arg3(first, second, third, fourth)
        if active_transport == nil then
            return false
        end
        return active_transport:send(channel, payload, reliable == true) == true
    end

    function handle.send_reliable(first, second, third)
        local channel, payload = arg2(first, second, third)
        return handle.send(channel, payload, true)
    end

    function handle.send_unreliable(first, second, third)
        local channel, payload = arg2(first, second, third)
        return handle.send(channel, payload, false)
    end

    function handle.push_local_input(first, second, third)
        local ts, input = arg2(first, second, third)
        if not is_finite(ts) then
            util.fail("invalid_argument", "net_sync:push_local_input timestamp 必须是有限数。")
        end
        next_input_seq = next_input_seq + 1
        local frame = {
            seq = next_input_seq,
            timestamp = ts,
            input = type(input) == "table" and util.deepcopy(input) or input,
        }
        if pending_count == pending_cap then
            -- 稳态满缓冲 O(1) 覆盖最旧帧，零 table.remove 搬移
            pending_ring[pending_head] = frame
            pending_head = (pending_head % pending_cap) + 1
        else
            local tail = ((pending_head - 1 + pending_count) % pending_cap) + 1
            pending_ring[tail] = frame
            pending_count = pending_count + 1
        end
        return next_input_seq
    end

    function handle.acknowledge_inputs(first, second)
        local ack_seq = arg1(first, second)
        if not is_finite_int(ack_seq) or ack_seq < 0 then
            util.fail("invalid_argument", "net_sync:acknowledge_inputs 需要非负整数 ack_seq。")
        end
        local effective_ack = math.min(ack_seq, next_input_seq)
        if effective_ack > last_acked_seq then
            last_acked_seq = effective_ack
        end
        while pending_count > 0 and pending_ring[pending_head].seq <= effective_ack do
            pending_ring[pending_head] = nil
            pending_head = (pending_head % pending_cap) + 1
            pending_count = pending_count - 1
        end
        local kept = {}
        for i = 0, pending_count - 1 do
            local idx = ((pending_head - 1 + i) % pending_cap) + 1
            local f = pending_ring[idx]
            kept[i + 1] = {
                seq = f.seq,
                timestamp = f.timestamp,
                input = type(f.input) == "table" and util.deepcopy(f.input) or f.input,
            }
        end
        return kept
    end

    function handle.pending_input_count()
        return pending_count
    end

    function handle.reconcile_position(...)
        local n = select("#", ...)
        local idx = (select(1, ...) == handle) and 2 or 1
        local auth_pos = select(idx, ...)
        local ack_seq = select(idx + 1, ...)
        local step_fn = select(idx + 2, ...)
        local current_pos = (n >= idx + 3) and select(idx + 3, ...) or nil
        local snap_threshold = (n >= idx + 4) and select(idx + 4, ...) or nil
        local blend_alpha = (n >= idx + 5) and select(idx + 5, ...) or nil

        local ax, ay, az = validate_vec3(auth_pos, "auth_pos")
        if type(step_fn) ~= "function" then
            util.fail("invalid_argument", "net_sync:reconcile_position 需要 step_fn(pos, frame)。")
        end

        local pending = handle.acknowledge_inputs(ack_seq)
        local rx, ry, rz = ax, ay, az
        for i = 1, #pending do
            local next_p = step_fn({ x = rx, y = ry, z = rz }, pending[i])
            rx, ry, rz = validate_vec3(next_p, "step_fn 返回值")
        end

        if current_pos == nil then
            return { x = rx, y = ry, z = rz, snapped = true, replayed_inputs = #pending, error_distance = 0 }
        end

        local cx, cy, cz = validate_vec3(current_pos, "current_pos")
        local threshold = snap_threshold == nil and 2.0 or snap_threshold
        local alpha = blend_alpha == nil and 0.25 or blend_alpha
        if not is_finite(threshold) or threshold < 0 then
            util.fail("invalid_argument", "net_sync:reconcile_position snap_threshold 必须是非负有限数。")
        end
        if not is_finite(alpha) then
            util.fail("invalid_argument", "net_sync:reconcile_position blend_alpha 必须是有限数。")
        end
        local dx, dy, dz = rx - cx, ry - cy, rz - cz
        local err_sq = dx * dx + dy * dy + dz * dz
        local err = math.sqrt(err_sq)

        if err_sq > threshold * threshold then
            return { x = rx, y = ry, z = rz, snapped = true, replayed_inputs = #pending, error_distance = err }
        end
        if err_sq < 1e-12 then
            return { x = rx, y = ry, z = rz, snapped = false, replayed_inputs = #pending, error_distance = 0 }
        end

        local k = clamp(alpha, 0, 1)
        return {
            x = cx + dx * k,
            y = cy + dy * k,
            z = cz + dz * k,
            snapped = false,
            replayed_inputs = #pending,
            error_distance = err,
        }
    end

    function handle.ingest_snapshot(first, second, third, fourth)
        local entity_id, server_time, snap = arg3(first, second, third, fourth)
        local eid_type = type(entity_id)
        if eid_type ~= "number" and eid_type ~= "string" then
            util.fail("invalid_argument", "net_sync:ingest_snapshot entity_id 必须是数字或非空字符串。")
        end
        if eid_type == "number" and not is_finite(entity_id) then
            util.fail("invalid_argument", "net_sync:ingest_snapshot entity_id 不能是 NaN 或 ±Inf。")
        end
        if eid_type == "string" and entity_id == "" then
            util.fail("invalid_argument", "net_sync:ingest_snapshot entity_id 不能为空字符串。")
        end
        if not is_finite(server_time) then
            util.fail("invalid_argument", "net_sync:ingest_snapshot server_time 必须是有限数。")
        end
        local sx, sy, sz = validate_vec3(snap, "snapshot")
        local entry = {
            server_time = server_time,
            x = sx,
            y = sy,
            z = sz,
            yaw = is_finite(snap.yaw) and snap.yaw or 0,
            state_flags = snap.state_flags or 0,
            hp = snap.hp,
            max_hp = snap.max_hp,
        }
        local ring = entity_snapshots[entity_id]
        local cap = opts.max_snapshots_per_entity
        if ring == nil then
            ring = { buf = { entry }, head = 1, count = 1 }
            entity_snapshots[entity_id] = ring
            return
        end

        local buf = ring.buf
        local head = ring.head
        local count = ring.count
        local newest_idx = ((head - 1 + count - 1) % cap) + 1
        local newest = buf[newest_idx]

        -- 稳态顺序到达 O(1) 环形追加与覆盖最旧项，零 table.remove 搬移
        if count == 0 or server_time > newest.server_time then
            if count == cap then
                buf[head] = entry
                ring.head = (head % cap) + 1
            else
                local tail_idx = ((head - 1 + count) % cap) + 1
                buf[tail_idx] = entry
                ring.count = count + 1
            end
            return
        end

        -- 乱序插入 / 同时间戳覆盖（仅罕见乱序包触发，受限于 cap）
        local temp = {}
        local inserted = false
        for i = 0, count - 1 do
            local cur = buf[((head - 1 + i) % cap) + 1]
            if not inserted and math.abs(cur.server_time - server_time) < 1e-9 then
                temp[#temp + 1] = entry
                inserted = true
            else
                if not inserted and server_time < cur.server_time then
                    temp[#temp + 1] = entry
                    inserted = true
                end
                temp[#temp + 1] = cur
            end
        end
        if not inserted then
            temp[#temp + 1] = entry
        end
        local start_idx = #temp > cap and (#temp - cap + 1) or 1
        local new_count = #temp - start_idx + 1
        for i = 1, cap do
            buf[i] = nil
        end
        for i = 1, new_count do
            buf[i] = temp[start_idx + i - 1]
        end
        ring.head = 1
        ring.count = new_count
    end

    function handle.sample_entity(first, second, third)
        local entity_id, render_time = arg2(first, second, third)
        local ring = entity_snapshots[entity_id]
        if ring == nil or ring.count == 0 then
            return nil
        end
        local buf = ring.buf
        local head = ring.head
        local n = ring.count
        local cap = opts.max_snapshots_per_entity
        local t = render_time == nil and handle.render_time() or render_time
        if not is_finite(t) then
            util.fail("invalid_argument", "net_sync:sample_entity render_time 必须是有限数。")
        end
        local first_s = buf[head]
        if n == 1 or t <= first_s.server_time then
            return {
                entity_id = entity_id,
                x = first_s.x,
                y = first_s.y,
                z = first_s.z,
                yaw = first_s.yaw,
                state_flags = first_s.state_flags,
                hp = first_s.hp,
                max_hp = first_s.max_hp,
                extrapolated = false,
            }
        end

        local last = buf[((head - 1 + n - 1) % cap) + 1]
        if t >= last.server_time then
            local dt = t - last.server_time
            local prev = buf[((head - 1 + n - 2) % cap) + 1]
            local span = last.server_time - prev.server_time
            if dt <= 1e-9 or span <= 1e-6 or opts.max_extrapolation <= 0 then
                return {
                    entity_id = entity_id,
                    x = last.x,
                    y = last.y,
                    z = last.z,
                    yaw = last.yaw,
                    state_flags = last.state_flags,
                    hp = last.hp,
                    max_hp = last.max_hp,
                    extrapolated = false,
                }
            end
            local ext_dt = math.min(dt, opts.max_extrapolation)
            local inv_span = 1 / span
            return {
                entity_id = entity_id,
                x = last.x + (last.x - prev.x) * inv_span * ext_dt,
                y = last.y + (last.y - prev.y) * inv_span * ext_dt,
                z = last.z + (last.z - prev.z) * inv_span * ext_dt,
                yaw = last.yaw,
                state_flags = last.state_flags,
                hp = last.hp,
                max_hp = last.max_hp,
                extrapolated = true,
            }
        end

        for i = 0, n - 2 do
            local a = buf[((head - 1 + i) % cap) + 1]
            local b = buf[((head - 1 + i + 1) % cap) + 1]
            if t >= a.server_time and t <= b.server_time then
                local span = b.server_time - a.server_time
                local alpha = span <= 1e-9 and 1 or clamp((t - a.server_time) / span, 0, 1)
                local attr = alpha >= 0.5 and b or a
                return {
                    entity_id = entity_id,
                    x = a.x + (b.x - a.x) * alpha,
                    y = a.y + (b.y - a.y) * alpha,
                    z = a.z + (b.z - a.z) * alpha,
                    yaw = lerp_angle(a.yaw, b.yaw, alpha),
                    state_flags = attr.state_flags,
                    hp = attr.hp,
                    max_hp = attr.max_hp,
                    extrapolated = false,
                }
            end
        end
        return nil
    end

    function handle.prune_entities(first, second, third)
        local now_server_t, max_silent = arg2(first, second, third)
        if not is_finite(now_server_t) then
            util.fail("invalid_argument", "net_sync:prune_entities now_server_t 必须是有限数。")
        end
        if not is_finite(max_silent) or max_silent < 0 then
            util.fail("invalid_argument", "net_sync:prune_entities max_silent_seconds 必须是非负有限数。")
        end
        local cap = opts.max_snapshots_per_entity
        local removed = 0
        for eid, ring in pairs(entity_snapshots) do
            if ring.count == 0 then
                entity_snapshots[eid] = nil
                removed = removed + 1
            else
                local newest = ring.buf[((ring.head - 1 + ring.count - 1) % cap) + 1]
                if (now_server_t - newest.server_time) > max_silent then
                    entity_snapshots[eid] = nil
                    removed = removed + 1
                end
            end
        end
        return removed
    end

    function handle.tracked_entity_count()
        local c = 0
        for _ in pairs(entity_snapshots) do
            c = c + 1
        end
        return c
    end

    function handle.align_server_clock(first, second)
        local auth_t = arg1(first, second)
        if not is_finite(auth_t) then
            util.fail("invalid_argument", "net_sync:align_server_clock 需要有限数时间戳。")
        end
        server_offset = auth_t - local_time
    end

    function handle.server_time()
        return local_time + server_offset
    end

    function handle.render_time()
        local t = handle.server_time() - opts.interpolation_delay
        if t < 0 then return 0 end
        return t
    end

    function handle.pump(first, second)
        local dt = arg1(first, second)
        dt = dt == nil and 0 or dt
        if not is_finite(dt) or dt < 0 then
            util.fail("invalid_argument", "net_sync:pump(dt) 需要非负有限数。")
        end
        local_time = local_time + dt
        if active_transport == nil then
            return 0
        end

        local buf = poll_scratch
        for i = #buf, 1, -1 do
            buf[i] = nil
        end
        local packets = active_transport:poll(buf)
        if type(packets) ~= "table" then
            return 0
        end

        -- 快照收到的包列表，防止监听器重入 pump() 覆写 poll_scratch（非重入时复用 dispatch_scratch 零分配）
        local count = #packets
        if count == 0 then
            return 0
        end
        local reentrant = pump_depth > 0
        pump_depth = pump_depth + 1
        local dispatched = reentrant and {} or dispatch_scratch
        for i = 1, count do
            dispatched[i] = packets[i]
        end
        if not reentrant then
            for i = #dispatched, count + 1, -1 do
                dispatched[i] = nil
            end
        end

        local ok, err = pcall(function()
            for i = 1, count do
                local pkt = dispatched[i]
                if type(pkt) == "table" and pkt.channel ~= nil then
                    local bucket = channel_handlers[pkt.channel]
                    if bucket ~= nil and #bucket.entries > 0 then
                        if bucket.dirty or bucket.snap == nil then
                            local entries = bucket.entries
                            local snap = {}
                            for j = 1, #entries do
                                snap[j] = entries[j].fn
                            end
                            bucket.snap = snap
                            bucket.dirty = false
                        end
                        local snap = bucket.snap
                        for j = 1, #snap do
                            snap[j](pkt)
                        end
                    end
                end
                session_state.publish(session, "net_packet", pkt)
                if type(pkt) == "table" and pkt.channel ~= nil then
                    local ch = pkt.channel
                    local ch_norm = (type(ch) == "number" and ch == 0) and 0 or ch
                    local ch_key = (type(ch_norm) == "number" and is_finite(ch_norm) and math.floor(ch_norm) == ch_norm and math.abs(ch_norm) <= 9007199254740991)
                        and string.format("%.0f", ch_norm)
                        or tostring(ch_norm)
                    session_state.publish(session, "net_channel_" .. ch_key, pkt)
                end
            end
        end)
        if not reentrant then
            for i = count, 1, -1 do
                dispatched[i] = nil
            end
        end
        pump_depth = pump_depth - 1
        if not ok then
            error(err, 0)
        end
        return count
    end

    function handle.save_data()
        -- 在线会话缓冲属于瞬态，不落盘污染本地单机存档
        return {}
    end

    function handle.validate(first, second)
        local data = (first == handle) and second or first
        if not util.is_table(data) or next(data) ~= nil then
            return "net_sync 存档 data 必须为空表。"
        end
        return nil
    end

    function handle.load_data(first, second, third)
        local st, data = arg2(first, second, third)
        util.expect(util.is_table(st) and util.is_table(data), "net_sync load_data 需要表参数。")
        local err = handle.validate(data)
        if err ~= nil then
            util.fail("save_invalid", err)
        end
        local s = session_state.section_data(st, CAP_NAME)
        for k in pairs(s) do s[k] = nil end
    end

    return handle
end

return M
