local config = require "skyext.config"
local log = require "skyext.log"

local M = {}

function M.validate()
    local limit = config.get_number("gate_send_buffer_limit_bytes") or 1024 * 1024
    assert(limit >= 1024 * 1024, "gate_send_buffer_limit_bytes must be at least 1 MiB")
    return limit
end

function M.warning(fd, kilobytes, close)
    -- Skynet 的 socket warning 使用 KiB，0 表示缓冲已经排空。
    local bytes = kilobytes * 1024
    local limit = M.validate()
    if bytes >= limit then
        log.warn("closing slow client", "fd", fd, "buffer_bytes", bytes, "limit", limit)
        close(fd)
        return true
    end
    return false
end

return M
