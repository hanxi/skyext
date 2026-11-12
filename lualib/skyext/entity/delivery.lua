local skynet = require "skynet"
local distributed_lock = require "skyext.distributed_lock"
local timer = require "skyext.timer"
local log = require "skyext.log"

local M = {}
M.__index = M

-- reliable_msg 会连上 mongo，加载期 require 会把尚未配置好的连接固化下来，
-- 因此推迟到首次投递时再取
local g_reliable_msg
local function reliable_msg()
    if not g_reliable_msg then
        g_reliable_msg = require "skyext.entity.reliable_msg"
    end
    return g_reliable_msg
end

function M.new(manager)
    return setmetatable({ manager = manager, enabled = manager.storage.persistent }, M)
end

function M:start(id)
    if not self.enabled then
        return
    end
    skynet.fork(function()
        local ok, err = self:pending(id)
        if not ok then
            log.warn("pending reliable messages retained", "id", id, "err", err)
        end
    end)
end

-- 投递一条消息。返回 ok, reason, message_fault。
-- message_fault 为 true 表示错在消息本身（没有对应 handler、handler 抛错），
-- 重投多少次结果都一样，要计入毒消息次数；为 false 表示环境问题
-- （租约失效、落库失败、ack 写库失败），换个时间重投就能成功，不计数。
function M:_deliver_one(entity, msg)
    local operation = msg.operation_key ~= nil
    local handlers = operation and self.manager.handler.operations or self.manager.handler.handlers
    local handler_func = handlers and handlers[msg.cmd]
    if not handler_func then
        return false, string.format("no handler for command %s", tostring(msg.cmd)), true
    end
    local input = operation and require("skyext.value").decode(msg.payload) or msg.args or {}
    local args = table.pack(table.unpack(input, 1, input.n or #input))
    args.n = args.n + 1
    args[args.n] = msg.msg_id
    local ok, err
    if operation then
        ok, err = xpcall(function()
            entity:operation("receive:" .. msg.operation_key, { cmd = msg.cmd, args = input }, function(draft, tx)
                return handler_func(draft, tx, table.unpack(args, 1, args.n))
            end)
        end, function(reason)
            return {
                reason = debug.traceback(tostring(reason)),
                retryable = require("skyext.entity.operations").is_retryable(reason),
            }
        end)
    else
        ok, err = xpcall(handler_func, debug.traceback, entity, table.unpack(args, 1, args.n))
    end
    if not ok then
        if operation then
            return false, err.reason, not err.retryable
        end
        return false, err, true
    end
    if entity.invalid or not distributed_lock.is_valid(entity.handle) then
        return false, "lease expired during handler", false
    end
    if not self.manager.storage.save(entity.id) then
        return false, "entity persistence failed", false
    end
    if entity.invalid or not distributed_lock.is_valid(entity.handle) then
        return false, "lease expired during persistence", false
    end
    local acked, reason = reliable_msg().mark_delivered(msg.msg_id)
    if not acked and reason ~= "already_delivered" then
        return false, reason, false
    end
    return true
end

-- 累计一条消息的投递失败次数，到上限则移入死信队列。
-- 返回 true 表示消息已被隔离，调用方可以跳过它继续处理后面的消息；
-- 返回 false 表示它还留在队列头部，整批投递必须停下来重试。
function M:_quarantine(entity, msg, reason)
    local rmsg = reliable_msg()
    local attempts, record_err = rmsg.record_failure(msg.msg_id, reason)
    if not attempts then
        -- 次数记不上就不能判死：宁可继续重投，也不能凭未知次数把消息误隔离
        log.error(
            "reliable message attempt count failed",
            "type",
            self.manager.type_name,
            "id",
            entity.id,
            "msg_id",
            msg.msg_id,
            "err",
            record_err
        )
        return false
    end
    local max_attempts = rmsg.max_attempts()
    if attempts < max_attempts then
        log.error(
            "reliable message delivery failed",
            "type",
            self.manager.type_name,
            "id",
            entity.id,
            "cmd",
            msg.cmd,
            "msg_id",
            msg.msg_id,
            "attempts",
            attempts,
            "max_attempts",
            max_attempts,
            "err",
            reason
        )
        return false
    end
    if not rmsg.mark_dead(msg.msg_id, reason) then
        return false
    end
    log.error(
        "reliable message moved to dead letter queue",
        "type",
        self.manager.type_name,
        "id",
        entity.id,
        "cmd",
        msg.cmd,
        "msg_id",
        msg.msg_id,
        "attempts",
        attempts,
        "err",
        reason
    )
    return true
end

function M:_pending_msgs(entity)
    local rmsg = reliable_msg()
    local msgs = rmsg.load_pending(self.manager.type_name, entity.id, { max_count = rmsg.DEFAULT_PAGE_SIZE })
    local quarantined = 0
    for _, msg in ipairs(msgs) do
        if entity.invalid or not distributed_lock.is_valid(entity.handle) then
            return false, "lease expired"
        end
        local ok, reason, message_fault = self:_deliver_one(entity, msg)
        if not ok then
            if not message_fault then
                log.error(
                    "reliable message delivery deferred",
                    "type",
                    self.manager.type_name,
                    "id",
                    entity.id,
                    "msg_id",
                    msg.msg_id,
                    "err",
                    reason
                )
                return false, reason
            end
            -- 毒消息没达到上限时仍然卡在队首：消息之间可能有先后依赖，
            -- 不能为了让队列往前走就跳过一条还可能成功的消息
            if not self:_quarantine(entity, msg, reason) then
                return false, reason
            end
            quarantined = quarantined + 1
        end
    end
    if quarantined > 0 or #msgs == rmsg.DEFAULT_PAGE_SIZE then
        -- 隔离掉毒消息后被它挡住的消息已经可以投递了，立刻再跑一轮
        skynet.fork(function()
            self:pending(entity.id)
        end)
    end
    return true
end

function M:cancel(entity)
    if entity.delivery_retry then
        entity.delivery_retry:cancel()
        entity.delivery_retry = nil
    end
end

function M:_retry(entity)
    if entity.delivery_retry or entity.invalid or entity.unloading or not distributed_lock.is_valid(entity.handle) then
        return
    end
    entity.delivery_retry = timer.timeout("reliable_retry:" .. tostring(entity.id), 5, function()
        entity.delivery_retry = nil
        local ok, err = self:pending(entity.id)
        if not ok then
            log.warn("reliable delivery retry failed", "id", entity.id, "err", err)
        end
    end)
end

-- 实体不存在（类型没开 auto_create、库里也没有这份文档）时，发给它的 pending 消息
-- 永远投不出去，又不会过期（TTL 索引只清已投递的）。整批移进死信队列，
-- 文档后来补上了还能用 dlq_replay 重放。调用方必须已经持有该实体的 gate
function M:_dead_letter_missing(entity_id)
    local rmsg = reliable_msg()
    local moved = 0
    while true do
        local msgs = rmsg.load_pending(self.manager.type_name, entity_id, { max_count = rmsg.DEFAULT_PAGE_SIZE })
        for _, msg in ipairs(msgs) do
            local ok, err = rmsg.mark_dead(msg.msg_id, "entity not found")
            if not ok and err ~= "not_pending" then
                log.error(
                    "dead-letter for missing entity failed",
                    "type",
                    self.manager.type_name,
                    "id",
                    entity_id,
                    "err",
                    err
                )
                return moved
            end
            moved = moved + 1
        end
        if #msgs < rmsg.DEFAULT_PAGE_SIZE then
            break
        end
    end
    if moved > 0 then
        log.error(
            "reliable messages for a missing entity moved to dead letter queue",
            "type",
            self.manager.type_name,
            "id",
            entity_id,
            "count",
            moved
        )
    end
    return moved
end

-- 投递实体的 pending 可靠消息。返回 true，或 false, reason, owner：
-- 锁在别的节点手里时 reason 为 "lock held"，owner 是持锁节点，调用方可以把唤醒转给它。
-- opts.loaded_only 为真时只投给本地已加载的实体，不会为了投递去加载
function M:pending(entity_id, opts)
    if not self.manager.storage.persistent then
        return false, "reliable delivery requires persistent storage"
    end
    local run = (opts and opts.loaded_only) and self.manager.with_loaded_entity or self.manager.with_entity
    local result = table.pack(pcall(run, self.manager, entity_id, function(entity)
        return self:_pending_msgs(entity)
    end))
    local err, owner
    if not result[1] then
        err = result[2]
    elseif not result[2] then
        err, owner = result[3], result[4]
    elseif not result[3] then
        err = result[4]
    else
        local entity = self.manager.entities[entity_id]
        if entity then
            self:cancel(entity)
        end
        return true
    end
    if err == "not found" then
        local ok, dead_err = pcall(self.manager._with_gate, self.manager, entity_id, function()
            -- 排队期间文档可能已经补上、实体已经加载，这时消息照常投递，不能移走
            if not self.manager.entities[entity_id] then
                self:_dead_letter_missing(entity_id)
            end
        end)
        if not ok then
            log.error(
                "dead-letter for missing entity failed",
                "type",
                self.manager.type_name,
                "id",
                entity_id,
                "err",
                dead_err
            )
        end
        return false, err
    end
    local entity = self.manager.entities[entity_id]
    if entity then
        self:_retry(entity)
    end
    return false, err, owner
end

return M
