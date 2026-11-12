local M = { handlers = {} }
function M.handlers.value(entity)
    return entity.data.value
end
return M
