-- 扫描离线实体的待发操作。所有节点可并发扫描，实体租约及稳定消息键负责仲裁。
local skynet = require "skynet"
local types = require "skyext.entity.types"
local router = require "skyext.entity.router"
local mongo = require "skyext.mongo_conn"
local timer = require "skyext.timer"
local log = require "skyext.log"
local type_name = ...
local conf = types.get(type_name)
local cursor
local stopping = false
local recovery_timer

local function scan()
    local coll = mongo.get_collection(conf.db_name, conf.db_coll)
    local query = { [conf.operations_field .. ".pending_count"] = { ["$gt"] = 0 } }
    if cursor then
        query[conf.id_field] = { ["$gt"] = cursor }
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
        cursor = row[conf.id_field]
        router.recover_operations(type_name, row[conf.id_field])
    end
    if #rows < 100 then
        cursor = nil
    end
end

skynet.start(function()
    skynet.register(".entity_operations_worker:" .. type_name)
    require("skyext.entity.operation_store").ensure_indexes()
    require("skyext.entity.reliable_msg").ensure_indexes()
    require("skyext.cmd_api").dispatch({
        stop = function()
            stopping = true
            recovery_timer:cancel()
            return true
        end,
    })
    local function attempt()
        local ok, err = pcall(function()
            if not stopping then
                scan()
            end
        end)
        if not ok then
            log.warn("outbox recovery scan failed", "type", type_name, "err", err)
        end
    end
    recovery_timer = timer.repeat_delayed("outbox_recovery", 5, attempt)
    require("skyext.node_shutdown_api").add_hook("drain", "stop")
    skynet.fork(attempt)
end)
