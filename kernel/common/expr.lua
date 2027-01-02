-- kernel/common/expr.lua -- Defold 兼容入口（一行转发，逻辑仍在 kernel/common/expr/init.lua）
--
-- 为什么需要这个文件：
--   `require("kernel.common.expr")` 在**标准 Lua 5.1** 里能命中 `kernel/common/expr/init.lua`
--   （因为 package.path 含 `?/init.lua`）。但 **Defold 的 Lua 模块解析没有这条规则**，
--   它只找与模块路径**逐字对应**的文件，于是报：
--       the Lua module '/kernel/common/expr.lua' can't be found
--   加这一个文件，两种环境都能解析到同一份实现，不复制逻辑。
return require("kernel.common.expr.init")
