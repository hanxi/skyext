local config = require "skyext.config"
local placement = require "skyext.entity.placement"

local M = {}

local g_types = nil

function M.lock_key(type_name, entity_id)
    assert(math.type(entity_id) == "integer", "entity id must be an integer")
    return string.format("entity/%s/%s", type_name, tostring(entity_id))
end

local function ensure_loaded()
    if g_types then
        return
    end
    -- 配置有可能还没注入（config.init 之前被 require 到），
    -- 这时候不能把空表缓存下来，否则之后永远都是 unknown entity type
    local types = config.get_table("entity_types")
    if type(types) ~= "table" then
        error("entity_types is not configured")
    end
    for name, conf in pairs(types) do
        assert(type(name) == "string" and name:match("^[%w_-]+$"), "invalid entity type name")
        if conf.operations_field then
            assert((conf.storage or "mongo") == "mongo", "operations require persistent storage")
            assert(
                type(conf.operations_field) == "string" and conf.operations_field:match("^[%w_]+$"),
                "invalid operations_field"
            )
            local limit = conf.operation_receipt_limit or 256
            assert(math.type(limit) == "integer" and limit > 0, "operation_receipt_limit must be a positive integer")
        end
    end
    g_types = types
end

function M.get(type_name)
    ensure_loaded()
    local t = g_types[type_name]
    if not t then
        error("unknown entity type: " .. tostring(type_name))
    end
    return t
end

function M.all()
    ensure_loaded()
    return g_types
end

function M.calc_node(type_name, entity_id)
    return placement.calc_node(type_name, M.get(type_name), entity_id)
end

function M.calc_agent_index(type_name, entity_id)
    local t = M.get(type_name)
    local agent_count = t.agent_count or 1
    return placement.hash(entity_id) % agent_count + 1
end

local FNV_OFFSET = 0xcbf29ce484222325
local FNV_PRIME = 0x100000001b3

-- 由字符串键确定性地算出实体 ID，给按名字寻址的实体用（比如每个 game 一份的排行榜）：
-- 任何节点拿同一个键都算出同一个 ID，不用查表。结果是正整数
function M.key_id(key)
    assert(type(key) == "string" and key ~= "", "entity key must be a non-empty string")
    local h = FNV_OFFSET
    for i = 1, #key do
        h = (h ~ string.byte(key, i)) * FNV_PRIME
    end
    h = h & 0x7fffffffffffffff
    if h == 0 then
        h = 1
    end
    return h
end

-- 作用域实体（类型配置了 scope）在作用域取值 value 上的那一份的 ID，
-- 比如 scoped_id("rank", "game1") 是 game1 的排行榜。任何节点直接算，不用查表
function M.scoped_id(type_name, value)
    local scope = M.get(type_name).scope
    assert(scope, "entity type has no scope: " .. tostring(type_name))
    assert(type(value) == "string" and value ~= "", "scope value must be a non-empty string")
    return M.key_id(type_name .. ":" .. scope .. ":" .. value)
end

-- 要主动加载的实体 ID：
--   scope 类型按区服目录里这一层的全部取值生成，开服后新 game 自动加入；
--   preload 列表里整数原样使用，字符串经 key_id 换算
function M.preload_ids(type_name)
    local t = M.get(type_name)
    local ids = {}
    if t.scope then
        -- 区服目录在 require 时会去连 realm 服务，只有作用域类型才拉进来
        local realm = require "skyext.realm"
        for _, value in ipairs(realm.scope_values(t.scope)) do
            ids[#ids + 1] = M.scoped_id(type_name, value)
        end
    end
    for _, key in ipairs(t.preload or {}) do
        ids[#ids + 1] = math.type(key) == "integer" and key or M.key_id(key)
    end
    return ids
end

function M.format_agent_service_name(type_name, index)
    return string.format(".entity_agent:%s:%d", type_name, index)
end

return M
