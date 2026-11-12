local log = require "skyext.log"

local M = {}

M.handlers = {}
M.operations = {}

-- 回调只修改草稿；余额和待发通知在同一文档中落库。
function M.handlers.transfer_coins(entity, key, target, amount)
    assert(math.type(target) == "integer" and target ~= entity.id, "invalid target")
    assert(math.type(amount) == "integer" and amount > 0, "invalid amount")
    return entity:operation(key, { target = target, amount = amount }, function(draft, tx, input)
        assert(draft.coins >= input.amount, "insufficient coins")
        draft.coins = draft.coins - input.amount
        tx.send("role", input.target, "credit_coins", { input.amount })
        return { balance = draft.coins }
    end)
end

function M.operations.credit_coins(draft, _, amount)
    assert(math.type(amount) == "integer" and amount > 0, "invalid amount")
    assert(draft.coins <= math.maxinteger - amount, "balance overflow")
    draft.coins = draft.coins + amount
    return { balance = draft.coins }
end

function M.handlers.get_online_info(entity)
    if not entity.session then
        return nil
    end
    return { rid = entity.id, name = entity.data.name }
end

function M.handlers.kick(entity)
    if entity.session then
        local session = require "skyext.entity.session"
        session.unbind_kick(entity.session.key, entity)
    end
    return true
end

-- 可靠消息的 handler：最后一个参数是 msg_id。消息至少投递一次，
-- 拿 msg_id 当邮件 id，重复投递时 mail 模块会认出来并跳过
function M.handlers.recv_mail(entity, mail, msg_id)
    mail.mail_id = msg_id
    if entity.modules.mail:receive(mail) then
        log.info("mail received", "rid", entity.id, "mail_id", msg_id)
    end
end

function M.on_load(entity)
    log.info("role entity loaded", "rid", entity.id)
end

function M.on_unload(entity)
    log.info("role entity unloading", "rid", entity.id)
end

-- entity.session 由 skyext.entity.session 维护，这里只放业务上的上下线逻辑
function M.on_bind_client(entity, session_key)
    log.info("role client bound", "rid", entity.id, "session", session_key)
end

function M.on_unbind_client(entity)
    log.info("role client unbound", "rid", entity.id)
end

-- 断线续接成功。**不是**一次上线：续接的全部意义就是这次网络抖动不构成上下线，
-- 所以 on_bind_client / on_unbind_client 都不会触发。在线时长、上线奖励、好友在线
-- 状态这类逻辑不要写在这里，它们属于那两个钩子
function M.on_resume_client(entity, session_key)
    log.info("role client resumed", "rid", entity.id, "session", session_key)
end

return M
