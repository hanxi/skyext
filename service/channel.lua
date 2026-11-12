local skynet = require "skynet"
local cluster = require "skynet.cluster"
local registry = require("skyext.channel_registry").new()
local types = require "skyext.entity.types"
local cmd_api = require "skyext.cmd_api"
local discovery = require "skyext.cluster_discovery"
local sproto_api = require "skyext.sproto_api"

local CMD = {}

function CMD.subscribe(...)
    registry:subscribe(...)
    return true
end

function CMD.unsubscribe(...)
    registry:unsubscribe(...)
end

function CMD.publish(key, name, args)
    local groups = {}
    for type_name, members in pairs(registry:members(key)) do
        for id, token in pairs(members) do
            local agent = types.format_agent_service_name(type_name, types.calc_agent_index(type_name, id))
            groups[agent] = groups[agent] or {}
            groups[agent][#groups[agent] + 1] = { id = id, token = token }
        end
    end
    if not next(groups) then
        return
    end
    -- 通知没有会话专属包头，同一节点编码一次；计数与重放仍由各实体会话维护。
    local packet = sproto_api.encode_notify(name, args)
    for agent, members in pairs(groups) do
        skynet.send(agent, "lua", "channel_push", members, key, packet)
    end
end

skynet.start(function()
    skynet.register(".channel")
    cluster.register(".channel", skynet.self())
    cmd_api.dispatch(CMD)
    discovery.register({ "channel" })
end)
