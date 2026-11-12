local M = {}
M.__index = M

function M.new()
    return setmetatable({ channels = {} }, M)
end

function M:subscribe(key, type_name, id, token)
    local members = self.channels[key] or {}
    self.channels[key] = members
    members[type_name] = members[type_name] or {}
    members[type_name][id] = token
end

function M:unsubscribe(key, type_name, id, token)
    local channel = self.channels[key]
    local members = channel and channel[type_name]
    if not members or members[id] ~= token then
        return
    end
    members[id] = nil
    if not next(members) then
        channel[type_name] = nil
    end
    if not next(channel) then
        self.channels[key] = nil
    end
end

function M:members(key)
    return self.channels[key] or {}
end

return M
