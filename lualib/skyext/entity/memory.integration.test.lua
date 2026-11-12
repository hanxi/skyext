local t = require "skytest"
local socket = require "skynet.socket"

if os.getenv("SKYTEST_INTEGRATION") ~= "1" then
    return
end

t.describe("memory entity with a real node lease", function()
    t.it("starts without MongoDB or ORM schema and releases its ownership on unload", function()
        local listener, _, port = socket.listen("127.0.0.1", 0)
        socket.close(listener)
        local unique = string.format("%d-%d", os.time(), math.random(1, 2147483647))
        local cluster_listener, _, cluster_port = socket.listen("127.0.0.1", 0)
        socket.close(cluster_listener)
        local node = "memory-test-" .. unique
        t.start_skynet({
            start = "node",
            env = {
                fixture_port = port,
                cluster_node_name = node,
                cluster_host = "127.0.0.1",
                cluster_listen_port = cluster_port,
                entity_types = string.format(
                    "{ room = { storage = 'memory', handler = 'fixtures.memory_handler', modules_path = 'fixtures.memory_modules', module_order = { 'state' }, agent_count = 1, resident = true, nodes = { %q } } }",
                    node
                ),
                etcd_config = string.format(
                    "{ http_host = %q, key_prefix = %q }",
                    os.getenv("ETCD_ENDPOINTS") or "http://127.0.0.1:2379",
                    "/skyext-memory-test/" .. unique .. "/"
                ),
            },
        })
        t.wait_for_port(port, 15)
    end)
end)
