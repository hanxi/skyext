local skynet = require "skynet"
local socket = require "skynet.socket"

-- Loading each agent may yield. The listener must remain closed throughout.
skynet.sleep(2)
local ok, fd = pcall(socket.open, "127.0.0.1", assert(tonumber(skynet.getenv("http_startup_test_port"))))
if ok and fd then
    socket.close(fd)
    error("HTTP listener accepted a connection before initial routers loaded")
end
return require "skyext.http_server.fixtures.public_router"
