local M = { handlers = {} }

function M.on_load(entity)
    assert(entity.modules.state.data.initialized)
    assert(package.loaded["skyext.dbmgr"] == nil)
    assert(package.loaded["game.orm.schema"] == nil)
    assert(package.loaded["skyext.entity.reliable_msg"] == nil)
    entity.data.value = entity.data.value + 1
end

function M.handlers.value(entity)
    return entity.data.value
end

return M
