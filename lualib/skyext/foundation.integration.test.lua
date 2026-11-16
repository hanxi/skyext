local t = require "skytest"
local skynet = require "skynet"
local socket = require "skynet.socket"
local value = require "skyext.value"
local placement = require "skyext.entity.placement"

if os.getenv("SKYTEST_INTEGRATION") ~= "1" then
    return
end

local function port()
    local fd, _, p = socket.listen("127.0.0.1", 0)
    socket.close(fd)
    return p
end

local function rpc(p, ...)
    local fd = assert(socket.open("127.0.0.1", p))
    socket.write(fd, value.encode({ ... }) .. "\n")
    local line = socket.readline(fd)
    socket.close(fd)
    local result = value.decode(assert(line, "fixture closed without a reply"))
    assert(result[1], result[2])
    return table.unpack(result, 2, result.n)
end

local function wait_for(predicate, timeout_ticks)
    local deadline = skynet.now() + (timeout_ticks or 2000)
    while skynet.now() < deadline do
        local ok, result = pcall(predicate)
        if ok and result then
            return
        end
        skynet.sleep(10)
    end
    error("condition did not converge")
end

local function client(p)
    local proto = require "sproto"
    local file = assert(io.open("example/build/proto/sproto.spb", "rb"))
    local schema = proto.new(file:read("a"))
    file:close()
    local host = schema:host("base.package")
    local encode = host:attach(schema)
    local c = { fd = assert(socket.open("127.0.0.1", p)), next = 0, recv = 0, pending = {} }
    function c:send(name, args)
        self.next = self.next + 1
        self.pending[self.next] = name
        local bytes = encode(name, args, self.next)
        socket.write(self.fd, string.pack(">I2", #bytes) .. bytes)
        return self.next
    end
    function c:read()
        local header = assert(socket.read(self.fd, 2), "client disconnected")
        local bytes = assert(socket.read(self.fd, string.unpack(">I2", header)))
        local kind, id, body = host:dispatch(bytes)
        if kind == "REQUEST" then
            self.recv = self.recv + 1
        else
            local name = self.pending[id]
            self.pending[id] = nil
            if name ~= "login.login" and name ~= "login.resume" and name ~= "login.ping" then
                self.recv = self.recv + 1
            end
        end
        return kind, id, body
    end
    return c
end

t.describe("multi-node framework foundation", function()
    t.it("preserves channel replay across gates and recovers an interrupted transfer on another node", function()
        local unique = tostring(os.time()) .. tostring(math.random(1, 100000))
        local nodes = { "world-a-" .. unique, "world-b-" .. unique }
        local controls, gates = { port(), port() }, { port(), port() }
        local dbname = "foundation_" .. unique
        local endpoint = os.getenv("ETCD_ENDPOINTS") or "http://127.0.0.1:2379"
        local prefix = "/foundation/" .. unique .. "/"
        local conf = string.format(
            [[{
            role = { handler = "fixtures.member", storage = "mongo", db_name = %q, db_coll = "role", id_field = "rid",
                auto_create = true, client_enabled = true, operations_field = "operations", nodes = { %q, %q }, agent_count = 1 },
            room = { handler = "fixtures.room", storage = "memory", nodes = { %q, %q }, agent_count = 1 }
        }]],
            dbname,
            nodes[1],
            nodes[2],
            nodes[1],
            nodes[2]
        )
        local mongo_conf = string.format(
            [[{
            [%q] = { connections = 1, cfg = { host = %q, port = %d }, collections = { role = {} } },
            entity = { connections = 1, cfg = { host = %q, port = %d }, collections = { entity_msg = {} } }
        }]],
            dbname,
            os.getenv("MONGO_HOST") or "127.0.0.1",
            tonumber(os.getenv("MONGO_PORT")) or 27017,
            os.getenv("MONGO_HOST") or "127.0.0.1",
            tonumber(os.getenv("MONGO_PORT")) or 27017
        )
        for i = 1, 2 do
            t.start_skynet({
                start = "node",
                env = {
                    fixture_port = controls[i],
                    fixture_gate_port = gates[i],
                    cluster_node_name = nodes[i],
                    cluster_host = "127.0.0.1",
                    cluster_listen_port = port(),
                    entity_types = conf,
                    mongo_config = mongo_conf,
                    etcd_config = string.format("{ http_host = %q, key_prefix = %q }", endpoint, prefix),
                    login_handler = "fixtures.authorize",
                    login_entity_type = "role",
                    sproto_schema_path = "example/build/proto/sproto.spb",
                },
            })
            t.wait_for_port(controls[i], 20)
        end
        local first = math.random(1000000, 2000000)
        while placement.select(nodes, first) ~= nodes[1] do
            first = first + 1
        end
        local second = first + 1
        while placement.select(nodes, second) ~= nodes[2] do
            second = second + 1
        end
        wait_for(function()
            return rpc(controls[1], "call", first, "snapshot").node == nodes[1]
                and rpc(controls[2], "call", second, "snapshot").node == nodes[2]
        end)
        t.expect(rpc(controls[2], "memory", second + 10000)).to.equal(true)

        local a, b = client(gates[2]), client(gates[1])
        for _, pair in ipairs({ { a, first }, { b, second } }) do
            pair[1]:send("login.login", { rid = pair[2], token = "fixture" })
            local _, _, response = pair[1]:read()
            t.expect(response.code).to.equal(0)
            pair[1].nonce = response.nonce
        end
        rpc(controls[1], "call", first, "watch", "team:test")
        rpc(controls[2], "call", second, "watch", "team:test")
        wait_for(function()
            return rpc(controls[1], "channel_nodes") == 2
        end)
        rpc(controls[2], "publish", "team:test", "online")
        for _, c in ipairs({ a, b }) do
            local kind, name, body = c:read()
            t.expect({ kind, name, body.text }).to.equal({ "REQUEST", "chat.message", "online" })
        end
        socket.close(a.fd)
        wait_for(function()
            return not rpc(controls[1], "call", first, "snapshot").online
        end)
        rpc(controls[2], "publish", "team:test", "offline")
        wait_for(function()
            return rpc(controls[1], "call", first, "snapshot").sent == 2
        end)
        local resumed = client(gates[1])
        resumed.next, resumed.recv = a.next, a.recv
        local request = resumed:send("login.resume", { rid = first, nonce = a.nonce, recv = a.recv })
        local got_response, got_replay = false, false
        for _ = 1, 2 do
            local kind, id, body = resumed:read()
            if kind == "RESPONSE" then
                t.expect(id).to.equal(request)
                t.expect(body.code).to.equal(0)
                t.expect(body.nonce ~= a.nonce).to.equal(true)
                got_response = true
            else
                t.expect(body.text).to.equal("offline")
                got_replay = true
            end
        end
        t.expect(got_response and got_replay).to.equal(true)
        resumed:send("login.ping", { recv = resumed.recv })
        local _, _, pong = resumed:read()
        t.expect(pong.sent).to.equal(resumed.recv)
        socket.close(resumed.fd)
        socket.close(b.fd)

        -- Fresh source/target entities ensure their five-second periodic timer
        -- cannot explain this result. Poll only Mongo after sending the intent.
        local prompt_source, prompt_target = second + 100001, second + 200001
        while placement.select(nodes, prompt_source) ~= nodes[1] do
            prompt_source = prompt_source + 1
        end
        while placement.select(nodes, prompt_target) ~= nodes[2] do
            prompt_target = prompt_target + 1
        end
        t.expect(rpc(controls[2], "call", prompt_target, "snapshot").coins).to.equal(100)
        t.expect(rpc(controls[2], "unload", prompt_target)).to.equal(true)
        local began = skynet.now()
        t.expect(rpc(controls[1], "call", prompt_source, "transfer_prompt", "prompt:1", prompt_target, 9)).to.equal(91)
        wait_for(function()
            return rpc(controls[2], "stored", prompt_target) == 109
        end, 200)
        t.expect(skynet.now() - began < 200).to.equal(true)
        t.expect(rpc(controls[1], "call", prompt_source, "transfer_prompt", "prompt:1", prompt_target, 9)).to.equal(91)
        t.expect(rpc(controls[2], "stored", prompt_target)).to.equal(109)

        local lease = rpc(controls[1], "lease")
        t.expect(rpc(controls[1], "call", first, "transfer", "transfer:1", second, 30)).to.equal(70)
        t.expect(rpc(controls[1], "call", first, "snapshot").pending).to.equal(1)
        rpc(controls[1], "crash")
        skynet.sleep(20)
        local etcd = assert(require("skyext.etcd").new({ http_host = endpoint, key_prefix = prefix }))
        t.expect(assert(etcd:revoke(lease)).status).to.equal(200)
        rpc(controls[2], "recover")
        wait_for(function()
            local source_state = rpc(controls[2], "call", first, "snapshot")
            local target_state = rpc(controls[2], "call", second, "snapshot")
            return source_state.coins == 70 and source_state.pending == 0 and target_state.coins == 130
        end)
        t.expect(rpc(controls[2], "call", first, "transfer", "transfer:1", second, 30)).to.equal(70)
        t.expect(rpc(controls[2], "call", second, "snapshot").coins).to.equal(130)

        -- 接收实体卸载后，丢失即时唤醒的队列消息也必须自主恢复。
        -- 只读 MongoDB 检查结果，避免 router.call 顺带加载实体掩盖恢复缺口。
        t.expect(rpc(controls[2], "unload", second)).to.equal(true)
        rpc(controls[2], "enqueue", second, "lost-wakeup:" .. unique, 7)
        wait_for(function()
            return rpc(controls[2], "stored", second) == 137
        end)
    end)
end)
