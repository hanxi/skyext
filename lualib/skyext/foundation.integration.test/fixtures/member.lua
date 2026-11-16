local config = require "skyext.config"
local channel = require "skyext.channel"
local M = { handlers = {}, operations = {} }

function M.on_load(entity)
    if entity.data.create_time == 0 then
        entity.data.coins = 100
        entity.data.create_time = os.time()
        assert(entity:save())
    end
end

function M.handlers.snapshot(entity)
    return {
        node = config.get("cluster_node_name"),
        coins = entity.data.coins,
        online = entity.session ~= nil,
        sent = entity.session_io and entity.session_io.sent or 0,
        pending = entity.data.operations.pending_count,
    }
end

function M.handlers.watch(entity, key)
    channel.subscribe(entity, key)
end

function M.handlers.transfer_prompt(entity, key, target, amount)
    return entity:operation(key, { target = target, amount = amount }, function(draft, tx, input)
        assert(draft.coins >= input.amount)
        draft.coins = draft.coins - input.amount
        tx.send("role", input.target, "credit", { input.amount })
        return draft.coins
    end)
end

function M.handlers.transfer(entity, key, target, amount)
    entity:cancel_timer("operations")
    local result = M.handlers.transfer_prompt(entity, key, target, amount)
    -- Keep the original crash boundary after confirmation, before dispatch.
    entity:cancel_timer("operations-ready")
    return result
end

function M.operations.credit(draft, _, amount)
    draft.coins = draft.coins + amount
    return draft.coins
end

return M
