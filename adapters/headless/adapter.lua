-- adapters/headless/adapter.lua -- 无引擎纯 Lua 宿主适配层（CLI / 服务端 / 测试 / 仿真）。
--
-- 提供：
--   * 内存级 content_source 与 persistence（零 io/os，可在最严格沙箱中运行）；
--   * 可选标准文件系统 fs_content_source / fs_persistence（显式按需使用 io.open/os.remove）；
--   * new_runtime(options) 快捷装配 kernel/multi/runtime。

local util = require("kernel.util")
local runtime = require("kernel.multi.runtime")
local shared = require("adapters.shared")

local M = {}

function M.memory_content_source(files)
    util.expect(type(files) == "table", "headless.memory_content_source 需要 {[path]=text} 表。")
    local store = {}
    for k, v in pairs(files) do
        store[(string.gsub(tostring(k), "^/+", ""))] = tostring(v)
    end
    return {
        read_text = function(path)
            local clean = (string.gsub(tostring(path), "^/+", ""))
            return store[clean]
        end,
    }
end

function M.memory_persistence(initial_slots)
    local slots = {}
    if type(initial_slots) == "table" then
        for k, v in pairs(initial_slots) do
            slots[tostring(k)] = v
        end
    end
    return {
        exists = function(slot)
            return slots[tostring(slot)] ~= nil
        end,
        save = function(slot, payload)
            slots[tostring(slot)] = type(payload) == "table" and util.deepcopy(payload) or payload
            return true
        end,
        load = function(slot)
            local v = slots[tostring(slot)]
            return type(v) == "table" and util.deepcopy(v) or v
        end,
        delete = function(slot)
            local key = tostring(slot)
            local existed = slots[key] ~= nil
            slots[key] = nil
            return existed
        end,
        slots = function()
            local out = {}
            for k in pairs(slots) do
                out[#out + 1] = k
            end
            table.sort(out)
            return out
        end,
    }
end

function M.fs_content_source(base_dir)
    if type(io) ~= "table" or type(io.open) ~= "function" then
        util.fail("invalid_argument", "当前 Lua 沙箱未暴露 io.open，无法使用 fs_content_source。")
    end
    local clean_base = base_dir and (string.gsub(base_dir, "[/\\]+$", "")) or nil
    return {
        read_text = function(path)
            local norm = shared.validate_rel_path(path, "headless.fs_content_source")
            if string.sub(norm, 1, 1) == "/" or norm:match("^[A-Za-z]+://") then
                util.fail("invalid_argument", "headless.fs_content_source 禁止绝对或协议路径：" .. tostring(path))
            end
            local full = clean_base and (clean_base .. "/" .. norm) or norm
            local f = io.open(full, "rb")
            if not f then
                return nil
            end
            local text = f:read("*a")
            f:close()
            return text
        end,
    }
end

function M.fs_persistence(save_dir)
    if type(io) ~= "table" or type(io.open) ~= "function" then
        util.fail("invalid_argument", "当前 Lua 沙箱未暴露 io.open，无法使用 fs_persistence。")
    end
    local clean_dir = (string.gsub(save_dir or ".", "[/\\]+$", ""))
    local function path_for(slot)
        local raw = tostring(slot)
        if raw == "" or raw == "." or raw == ".." or raw:find("..", 1, true) ~= nil then
            util.fail("invalid_argument", "headless.fs_persistence 存档槽位名非法：" .. raw)
        end
        local safe = (string.gsub(raw, "[^%w_%-]", "_"))
        return clean_dir .. "/save_" .. safe .. ".json"
    end
    local tmp_seq = 0
    return {
        exists = function(slot)
            local f = io.open(path_for(slot), "rb")
            if f then
                f:close()
                return true
            end
            return false
        end,
        save = function(slot, payload)
            if type(payload) ~= "string" then
                util.fail("invalid_argument", "headless.fs_persistence.save 需要字符串负载（请使用 save_format='json'），实际 " .. type(payload))
            end
            local target = path_for(slot)
            local data = payload
            local can_rename = type(os) == "table" and type(os.rename) == "function"
            if not can_rename then
                local f, err = io.open(target, "wb")
                if not f then
                    util.fail("save_failed", "写入存档文件失败（请确认目录已存在）：" .. tostring(err))
                end
                local ok_w, err_w = f:write(data)
                local ok_c, err_c = f:close()
                if not ok_w or not ok_c then
                    util.fail("save_failed", "写入或刷盘存档文件失败：" .. tostring(err_w or err_c))
                end
                return true
            end
            tmp_seq = tmp_seq + 1
            local unique = tostring(tmp_seq) .. "_" .. (string.gsub(tostring({}), "[^%w]", ""))
            local tmp = target .. "." .. unique .. ".tmp"
            local bak = target .. "." .. unique .. ".bak"
            local f, err = io.open(tmp, "wb")
            if not f then
                util.fail("save_failed", "写入临时存档文件失败（请确认目录已存在）：" .. tostring(err))
            end
            local ok_w, err_w = f:write(data)
            local ok_c, err_c = f:close()
            if not ok_w or not ok_c then
                if type(os.remove) == "function" then os.remove(tmp) end
                util.fail("save_failed", "写入或刷盘临时存档失败：" .. tostring(err_w or err_c))
            end
            local ok_mv, err_mv = os.rename(tmp, target)
            if not ok_mv then
                -- Windows 下 os.rename 不能覆盖已存在目标：先备份旧目标再换入，失败则回滚旧目标避免双丢
                local had_backup = os.rename(target, bak)
                ok_mv, err_mv = os.rename(tmp, target)
                if ok_mv then
                    if had_backup and type(os.remove) == "function" then os.remove(bak) end
                else
                    if had_backup then os.rename(bak, target) end
                    if type(os.remove) == "function" then os.remove(tmp) end
                    util.fail("save_failed", "原子替换存档文件失败：" .. tostring(err_mv))
                end
            end
            return true
        end,
        load = function(slot)
            local f = io.open(path_for(slot), "rb")
            if not f then
                return nil
            end
            local text = f:read("*a")
            f:close()
            return text
        end,
        delete = type(os) == "table" and type(os.remove) == "function" and function(slot)
            local ok = os.remove(path_for(slot))
            return ok == true
        end or nil,
    }
end

function M.noop_logger()
    return {
        info = function() end,
        warn = function() end,
        error = function() end,
    }
end

function M.new_runtime(options)
    options = options or {}
    local files = options.files
    local src = options.content_source or (files and M.memory_content_source(files) or nil)
    local persist = options.persistence or M.memory_persistence()
    return runtime.new_runtime(shared.forward_runtime_options(options, {
        content_source = src,
        persistence = persist,
        save_format = options.save_format or "json",
        log = options.log or M.noop_logger(),
    }))
end

return M
