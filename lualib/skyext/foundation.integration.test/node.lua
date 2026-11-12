local skynet = require "skynet"
local socket = require "skynet.socket"
local router = require "skyext.entity.router"
local value = require "skyext.value"

skynet.start(function()
    for _, name in ipairs({ "role", "room" }) do
        local manager = skynet.newservice("entity_agentmgr", name)
        assert(skynet.call(manager, "lua", "start"))
    end
    -- 故障测试按需重新启动扫描器，固定提交后、派发前的崩溃窗口。
    local worker = skynet.localname(".entity_delivery_worker:role")
    if worker then
        skynet.kill(worker)
    end
    local login = skynet.newservice("login")
    local gate = skynet.newservice("gate_tcp")
    skynet.call(gate, "lua", "open", {
        address = "127.0.0.1",
        port = tonumber(skynet.getenv("fixture_gate_port")),
        login = login,
        maxclient = 20,
    })
    local commands = {}
    function commands.call(id, cmd, ...)
        local ok, result = router.call("role", id, cmd, ...)
        assert(ok, result)
        return result
    end
    function commands.publish(key, text)
        return require("skyext.channel").publish(key, "chat.message", { channel = key, text = text })
    end
    function commands.channel_nodes()
        return #require("skyext.cluster_discovery").nodes("channel")
    end
    function commands.memory(id)
        assert(router.create("room", id, { value = 42 }))
        local ok, result = router.call_loaded("room", id, "value")
        assert(ok and result == 42)
        assert(router.unload("room", id))
        assert(not router.call("room", id, "value"))
        return true
    end
    function commands.lease()
        return require("skyext.node_lease").id()
    end
    function commands.crash()
        skynet.timeout(10, skynet.abort)
        return true
    end
    function commands.recover()
        skynet.newservice("entity_delivery_worker", "role")
        return true
    end
    function commands.enqueue(id, key, amount)
        -- 模拟队列已提交、生产者尚未发出唤醒就退出；不加载接收实体。
        return require("skyext.entity.reliable_msg").save_once(key, "role", id, "credit", { amount })
    end
    function commands.unload(id)
        return router.unload("role", id)
    end
    function commands.stored(id)
        local conf = require("skyext.entity.types").get("role")
        return require("skyext.mongo_conn").get_collection(conf.db_name, conf.db_coll):find_one({ rid = id }).coins
    end
    local listener = socket.listen("127.0.0.1", tonumber(skynet.getenv("fixture_port")))
    socket.start(listener, function(fd)
        skynet.fork(function()
            socket.start(fd)
            local line = socket.readline(fd)
            if line then
                local args = value.decode(line)
                local result = table.pack(xpcall(commands[args[1]], debug.traceback, table.unpack(args, 2)))
                socket.write(fd, value.encode(result) .. "\n")
            end
            socket.close(fd)
        end)
    end)
end)
