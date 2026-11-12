-- 成员属于实体而非 socket；短暂断线后仍通过同一会话缓冲重放。
local skynet = require "skynet"
local cluster = require "skynet.cluster"
local config = require "skyext.config"
local discovery = require "skyext.cluster_discovery"

local M = {}
local service

local function local_service()
    if not service then
        service = skynet.uniqueservice("channel")
    end
    return service
end

local function valid_key(key)
    assert(type(key) == "string" and #key > 0 and #key <= 256, "invalid channel key")
end

function M.subscribe(entity, key)
    valid_key(key)
    assert(not entity.invalid and not entity.unloading, "entity unavailable")
    local token = assert(entity.handle.fence, "channel member needs a fenced entity")
    entity.channels = entity.channels or {}
    skynet.call(local_service(), "lua", "subscribe", key, entity.type_name, entity.id, token)
    entity.channels[key] = token
end

function M.unsubscribe(entity, key)
    valid_key(key)
    local token = entity.channels and entity.channels[key]
    if token then
        entity.channels[key] = nil
        skynet.send(local_service(), "lua", "unsubscribe", key, entity.type_name, entity.id, token)
    end
end

function M.detach(entity)
    for key in pairs(entity.channels or {}) do
        M.unsubscribe(entity, key)
    end
end

-- 发布是实时通知，不是可靠消息。每个节点只投递一次，节点内按 agent 批量扇出。
function M.publish(key, name, args)
    valid_key(key)
    assert(type(name) == "string" and name ~= "", "protocol name is required")
    local failed = {}
    local self = config.get("cluster_node_name")
    for _, node in ipairs(discovery.nodes("channel")) do
        local ok
        if node == self then
            ok = pcall(skynet.send, local_service(), "lua", "publish", key, name, args)
        else
            ok = pcall(cluster.send, node, ".channel", "publish", key, name, args)
        end
        if not ok then
            failed[#failed + 1] = node
        end
    end
    return #failed == 0, failed
end

return M
