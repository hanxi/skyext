local M = {}
M.__index = M

function M.new(_, data)
    return setmetatable({ data = data }, M)
end

function M:on_load()
    self.data.initialized = true
end

return M
