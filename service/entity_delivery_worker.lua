-- 恢复待发操作与丢失唤醒的队列消息。扫描不依赖实体在线或生产者存活。
local skynet = require "skynet"
local types = require "skyext.entity.types"
local router = require "skyext.entity.router"
local mongo = require "skyext.mongo_conn"
local timer = require "skyext.timer"
local log = require "skyext.log"
local reliable_msg = require "skyext.entity.reliable_msg"
local type_name = ...
local conf = types.get(type_name)
local outbox_cursor
local message_cursor
local stopping = false
local recovery_timer

local function scan_outboxes()
    if not conf.operations_field then
        return
    end
    local coll = mongo.get_collection(conf.db_name, conf.db_coll)
    local query = { [conf.operations_field .. ".pending_count"] = { ["$gt"] = 0 } }
    if outbox_cursor then
        query[conf.id_field] = { ["$gt"] = outbox_cursor }
    end
    local rows = coll:find_many(query, {
        projection = { [conf.id_field] = 1 },
        sort = { [conf.id_field] = 1 },
        limit = 100,
    })
    for _, row in ipairs(rows) do
        if stopping then
            return
        end
        outbox_cursor = row[conf.id_field]
        local ok, err = pcall(router.recover_operations, type_name, outbox_cursor)
        if not ok then
            log.warn("outbox recovery wakeup failed", "type", type_name, "id", outbox_cursor, "err", err)
        end
    end
    if #rows < 100 then
        outbox_cursor = nil
    end
end

local function scan_messages()
    local targets, next_cursor = reliable_msg.pending_targets(type_name, message_cursor)
    for _, id in ipairs(targets) do
        if stopping then
            return
        end
        local ok, sent = pcall(router.poke_reliable, type_name, id)
        if not ok or not sent then
            log.warn("reliable recovery wakeup failed", "type", type_name, "id", id)
        end
    end
    message_cursor = next_cursor
end

skynet.start(function()
    skynet.register(".entity_delivery_worker:" .. type_name)
    if conf.operations_field then
        require("skyext.entity.operation_store").ensure_indexes()
    end
    reliable_msg.ensure_indexes()
    require("skyext.cmd_api").dispatch({
        stop = function()
            stopping = true
            recovery_timer:cancel()
            return true
        end,
    })
    local function attempt()
        for _, scan in ipairs({ scan_messages, scan_outboxes }) do
            if stopping then
                return
            end
            local ok, err = pcall(scan)
            if not ok then
                log.warn("entity delivery recovery scan failed", "type", type_name, "err", err)
            end
        end
    end
    recovery_timer = timer.repeat_delayed("entity_delivery_recovery", 5, attempt)
    require("skyext.node_shutdown_api").add_hook("drain", "stop")
    skynet.fork(attempt)
end)
