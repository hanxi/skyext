local skynet = require "skynet"
local socket = require "skynet.socket"

skynet.start(function()
    local manager = skynet.newservice("entity_agentmgr", "room")
    assert(skynet.call(manager, "lua", "start"))
    local router = require "skyext.entity.router"
    local lock = require "skyext.distributed_lock"
    local key = require("skyext.entity.types").lock_key("room", 7)
    assert(router.create("room", 7, { value = 41 }))
    local called, value = router.call("room", 7, "value")
    assert(called and value == 42)
    assert(lock.owner(key) == skynet.getenv("cluster_node_name"))
    called, value = router.call_loaded("room", 7, "value")
    assert(called and value == 42)
    assert(not router.create("room", 7))
    assert(router.unload("room", 7))
    assert(lock.owner(key) == nil)
    assert(not router.call_loaded("room", 7, "value"))
    assert(not router.call("room", 7, "value"))
    assert(skynet.call(manager, "lua", "shutdown", 5) == 0)
    assert(require("skyext.cluster_discovery").shutdown())
    assert(require("skyext.node_lease").shutdown())
    local listener = socket.listen("127.0.0.1", tonumber(skynet.getenv("fixture_port")))
    socket.start(listener, function(fd)
        socket.close(fd)
    end)
end)
