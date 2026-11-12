local lfs = require "lfs"
local log = require "skyext.log"

local M = {}
M.__index = M

local function resolve_modules_dir(modules_path)
    local namespace = modules_path:gsub("%.", "/")
    -- 与 require 使用相同的搜索顺序，既支持节点目录，也支持游戏公共库。
    for pattern in package.path:gmatch("[^;]+") do
        local prefix = pattern:match("^(.-)%?%.lua$") or pattern:match("^(.-)%?/init%.lua$")
        if prefix then
            local candidate = prefix .. namespace
            if lfs.attributes(candidate, "mode") == "directory" then
                return candidate
            end
        end
    end
    return nil
end

function M.discover(modules_path, order)
    local dir = assert(resolve_modules_dir(modules_path), "entity modules directory not found: " .. modules_path)

    local result = {}
    for entry in lfs.dir(dir) do
        if entry ~= "." and entry ~= ".." then
            local full = dir .. "/" .. entry
            if lfs.attributes(full, "mode") == "directory" then
                local has_init = lfs.attributes(full .. "/init.lua") ~= nil
                local has_request = lfs.attributes(full .. "/request.lua") ~= nil
                if has_init or has_request then
                    -- 把「磁盘上有哪些文件」一并带给 agent：agent 据此精确 require，
                    -- 文件在却 require 不到时能直接报错，而不是当成「这个模块没有客户端协议」
                    result[#result + 1] = { name = entry, init = has_init, request = has_request }
                end
            end
        end
    end
    table.sort(result, function(a, b)
        return a.name < b.name
    end)
    if order then
        local by_name = {}
        for _, mod in ipairs(result) do
            by_name[mod.name] = mod
        end
        local ordered = {}
        for _, name in ipairs(order) do
            ordered[#ordered + 1] = assert(by_name[name], "unknown or duplicate entity module: " .. tostring(name))
            by_name[name] = nil
        end
        assert(not next(by_name), "module_order must list every discovered entity module")
        return ordered
    end
    return result
end

function M.new(data_modules, module_order)
    data_modules = data_modules or {}
    if not module_order then
        module_order = {}
        for name in pairs(data_modules) do
            module_order[#module_order + 1] = name
        end
        table.sort(module_order)
    end
    local seen = {}
    for _, name in ipairs(module_order) do
        assert(data_modules[name] and not seen[name], "unknown or duplicate data module: " .. tostring(name))
        seen[name] = true
    end
    for name in pairs(data_modules) do
        assert(seen[name], "module order is missing data module: " .. name)
    end
    return setmetatable({ data_modules = data_modules, module_order = module_order }, M)
end

function M:init(entity)
    if not next(self.data_modules) then
        return
    end
    if entity.data.modules == nil then
        entity.data.modules = {}
    end
    entity.modules = {}
    -- on_load 已经跑完的模块；初始化中途失败时只有这些模块需要补 on_unload
    entity.loaded_modules = {}
    for _, name in ipairs(self.module_order) do
        local mod = self.data_modules[name]
        if entity.data.modules[name] == nil then
            entity.data.modules[name] = {}
        end
        local instance = mod.new(entity, entity.data.modules[name])
        assert(type(instance) == "table", "entity module must construct a table: " .. name)
        entity.modules[name] = instance
    end
end

function M:load(entity)
    if not entity.modules then
        return true
    end
    for _, name in ipairs(self.module_order) do
        local mod_inst = entity.modules[name]
        if mod_inst and mod_inst.on_load then
            local ok, err = xpcall(mod_inst.on_load, debug.traceback, mod_inst)
            if not ok then
                log.error(
                    "module on_load failed",
                    "type",
                    entity.type_name,
                    "id",
                    entity.id,
                    "module",
                    name,
                    "err",
                    err
                )
                return false, err
            end
        end
        -- 记下已经加载完成的模块：初始化在中途失败时，这些模块的 on_unload 仍然要跑
        entity.loaded_modules[name] = true
    end
    return true
end

-- only_loaded: 只卸载 on_load 已经跑完的模块。初始化中途失败时必须这样，
-- 否则 on_load 没跑过的模块会被 on_unload 拆一遍不存在的状态
function M:unload(entity, only_loaded)
    if not entity.modules then
        return true
    end
    -- 卸载失败会重试，已经完成的模块不能再跑一次 on_unload
    local done = entity.unloaded_modules
    if not done then
        done = {}
        entity.unloaded_modules = done
    end
    local loaded = entity.loaded_modules
    for i = #self.module_order, 1, -1 do
        local name = self.module_order[i]
        local mod_inst = entity.modules[name]
        local need_unload = mod_inst and mod_inst.on_unload ~= nil and not done[name]
        if need_unload and only_loaded then
            need_unload = loaded ~= nil and loaded[name] == true
        end
        if need_unload then
            local ok, err = xpcall(mod_inst.on_unload, debug.traceback, mod_inst)
            if not ok then
                log.error(
                    "module on_unload failed",
                    "type",
                    entity.type_name,
                    "id",
                    entity.id,
                    "module",
                    name,
                    "err",
                    err
                )
                return false, err
            end
            done[name] = true
        end
    end
    return true
end

return M
