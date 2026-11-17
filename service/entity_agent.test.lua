local t = require "skytest"
local skynet = require "skynet"
local queue = require "skynet.queue"
local fs = require "skyext.util.fs"
local lfs = require "lfs"
local errcode = require "skyext.errcode"

local source = fs.join(fs.absolute(os.getenv("SKYTEST_ROOT") or lfs.currentdir()), "service/entity_agent.lua")

-- 网关的注册名。登录服务转过来的绑定请求必须说清楚连接落在哪个网关上，
-- 裸 TCP 和 WebSocket 是两个进程
local GATE = ".gate_tcp"

local function harness(opts)
    opts = opts or {}
    local h = {
        events = {},
        bound = {},
        calls = {},
        deliveries = 0,
        cluster_calls = 0,
        registered_modules = {},
    }
    local noop = function() end
    local gates = {}
    local entity = { id = 7, data = { name = "before" } }
    h.entity = entity
    local fake_mgr = {}
    function fake_mgr:with_entity(id, f)
        t.expect(id).to.equal(7)
        local gate = gates[id]
        if not gate then
            gate = queue()
            gates[id] = gate
        end
        return gate(function()
            if h.with_entity_error then
                return false, h.with_entity_error, h.with_entity_owner
            end
            local result = table.pack(f(entity))
            return true, table.unpack(result, 1, result.n)
        end)
    end
    function fake_mgr:with_loaded_entity(id, f)
        t.expect(id).to.equal(7)
        if h.lease_expired then
            return false, "expired"
        end
        return self:with_entity(id, f)
    end
    function fake_mgr:ensure_loaded(id)
        t.expect(id).to.equal(7)
        if h.ensure_error then
            return false, h.ensure_error
        end
        return true, entity
    end
    function fake_mgr:unload_all()
        h.events[#h.events + 1] = "unload_all"
        return h.unload_remaining or 0
    end
    function fake_mgr:unload(id)
        t.expect(id).to.equal(7)
        h.events[#h.events + 1] = "unload"
        return h.unload_ok ~= false
    end
    function fake_mgr:create(id, initial)
        t.expect(id).to.equal(7)
        h.initial = initial
        if h.create_error then
            return false, h.create_error, h.create_owner
        end
        return true, entity
    end
    fake_mgr.delivery = {}
    function fake_mgr.delivery:pending(id, opts)
        t.expect(id).to.equal(7)
        h.deliveries = h.deliveries + 1
        h.deliver_opts = opts
        if h.with_entity_error then
            return false, h.with_entity_error, h.with_entity_owner
        end
        return h.deliver_ok ~= false, h.deliver_error
    end
    h.mgr = fake_mgr

    local fake_session = {}
    function fake_session.init(manager)
        t.expect(manager).to.equal(fake_mgr)
        if opts.session_init then
            opts.session_init()
        end
    end
    function fake_session.key(gate_node, fd)
        return gate_node .. "/" .. tostring(fd)
    end
    function fake_session.get_entity(key)
        return h.bound[key]
    end
    function fake_session.bind(gate_node, gate_service, fd, e, owner_service)
        if h.session_bind_result == false then
            return false
        end
        local key = fake_session.key(gate_node, fd)
        h.bound[key] = e
        e.session = { gate_node = gate_node, gate_service = gate_service, fd = fd, key = key }
        h.bind_gate_service = gate_service
        h.bind_owner = owner_service
        h.events[#h.events + 1] = "bind"
        return true, "nonce-" .. tostring(fd)
    end
    function fake_session.resume(gate_node, gate_service, fd, e, owner_service, nonce, recv)
        if h.session_resume_code and h.session_resume_code ~= errcode.OK then
            return h.session_resume_code
        end
        local key = fake_session.key(gate_node, fd)
        if e.session then
            h.bound[e.session.key] = nil
        end
        h.bound[key] = e
        e.session = { gate_node = gate_node, gate_service = gate_service, fd = fd, key = key }
        h.resume_args = { nonce = nonce, recv = recv, owner = owner_service }
        h.events[#h.events + 1] = "resume"
        return errcode.OK, "nonce-" .. tostring(fd), 42
    end
    function fake_session.replay()
        h.events[#h.events + 1] = "replay"
    end
    fake_session.cmds = { ping = function() end }
    function fake_session.push_encoded(e, packet)
        h.pushed = { entity = e, packet = packet }
    end
    function fake_session.unbind(key)
        local e = h.bound[key]
        h.bound[key] = nil
        if e and e.session and e.session.key == key then
            e.session = nil
        end
        h.events[#h.events + 1] = "unbind"
    end
    function fake_session.unbind_kick(key, expected_entity)
        t.expect(expected_entity).to.equal(h.bound[key])
        fake_session.unbind(key)
        h.events[#h.events + 1] = "kick"
    end

    local fake_cluster = {}
    function fake_cluster.call(node, agent, command, id, ...)
        h.cluster_call = { node, agent, command, id, ... }
        h.cluster_calls = h.cluster_calls + 1
        if h.cluster_error then
            error(h.cluster_error)
        end
        if h.release_clears_lock then
            -- 上一个持有者真的放了手：之后的重试应该能拿到实体
            h.with_entity_error = nil
            h.lock_error = nil
        end
        if command ~= "unload_entity" then
            -- 持锁节点对转发请求的回复
            return table.unpack(h.remote_reply or { true }, 1, h.remote_reply and h.remote_reply.n or 1)
        end
        return h.cluster_released ~= false
    end

    h.handler = {
        handlers = {
            change = function(e, value)
                h.events[#h.events + 1] = "handler-start"
                if h.pause_handler then
                    skynet.sleep(5)
                end
                e.data.name = value
                h.events[#h.events + 1] = "handler-end"
                return value, nil, 3
            end,
        },
        on_bind_client = function(_, key)
            h.events[#h.events + 1] = "on_bind:" .. key
        end,
        on_unbind_client = function()
            h.events[#h.events + 1] = "on_unbind"
        end,
        on_resume_client = function(_, key)
            h.events[#h.events + 1] = "on_resume:" .. key
        end,
    }
    local fake_skynet = setmetatable({
        start = function(fn)
            h.boot = fn
        end,
        register = function(name)
            h.registered = name
        end,
    }, { __index = skynet })
    local imports = {
        skynet = fake_skynet,
        ["skyext.cmd_api"] = {
            dispatch = function(commands)
                h.CMD = commands
            end,
        },
        ["skyext.entity.types"] = {
            get = function()
                return opts.type_config or { client_enabled = true, handler = "entity_handler.role" }
            end,
            format_agent_service_name = function()
                return ".entity_agent:role:1"
            end,
            calc_agent_index = function()
                return 1
            end,
        },
        ["skyext.entity.entitymgr"] = {
            NOT_LOADED = "not loaded",
            new = function(_, _, loaded_handler, modules, order)
                h.loaded_handler = loaded_handler
                h.data_modules = modules
                h.module_order = order
                return fake_mgr
            end,
        },
        ["skyext.config"] = {
            get = function(key)
                if key == "cluster_node_name" then
                    return "node-a"
                end
            end,
        },
        ["skyext.distributed_lock"] = {
            shutdown = function()
                h.lock_closed = (h.lock_closed or 0) + 1
                return true
            end,
        },
        ["skyext.entity.session"] = fake_session,
        ["skyext.log"] = { info = noop, warn = noop, error = noop },
        ["skyext.errcode"] = errcode,
        ["skynet.cluster"] = fake_cluster,
        ["entity_handler.role"] = h.handler,
        ["skyext.sproto_api"] = {
            register_module = function(name, module, request)
                t.expect(module).to.equal(fake_session)
                h.registered_modules[#h.registered_modules + 1] = { name = name, request = request }
            end,
        },
    }
    for name, mod in pairs(opts.module_sources or {}) do
        imports[name] = mod
    end
    local env = setmetatable({
        require = function(name)
            if opts.before_require then
                opts.before_require(name)
            end
            return imports[name] or require(name)
        end,
    }, { __index = _G })
    assert(loadfile(source, "t", env))("role", "1")
    h.boot()
    h.start_conf = { modules_path = "modules", modules = opts.modules or {} }
    if not opts.manual_start then
        h.CMD.start(h.start_conf)
    end
    return h
end

t.describe("entity_agent startup ingress", function()
    t.it("holds requests before start and during yielding module initialization", function()
        local entered, release = {}, {}
        local loading = false
        local h = harness({
            manual_start = true,
            before_require = function(name)
                if name == "entity_handler.role" then
                    loading = true
                    skynet.wakeup(entered)
                    skynet.wait(release)
                end
            end,
        })
        local replies = {}
        skynet.fork(function()
            replies.early = table.pack(h.CMD.bind_session(7, "gate", GATE, 1))
        end)
        skynet.sleep(1)
        t.expect(next(h.bound)).to.be_nil()
        local started = false
        skynet.fork(function()
            h.CMD.start(h.start_conf)
            started = true
        end)
        if not loading then
            skynet.wait(entered)
        end
        skynet.fork(function()
            replies.during = table.pack(h.CMD.entity_call(7, "change", "after-start"))
        end)
        skynet.sleep(1)
        t.expect(replies).to.equal({})
        t.expect(h.events).to.equal({})
        skynet.wakeup(release)
        while not replies.early or not replies.during do
            skynet.sleep(1)
        end
        t.expect(started).to.equal(true)
        t.expect(replies.early).to.equal(table.pack(errcode.OK, "nonce-1"))
        t.expect(replies.during).to.equal(table.pack(true, "after-start", nil, 3))
        t.expect(h.bound["gate/1"]).to.equal(h.entity)
    end)

    t.it("does not expose an entity manager before session initialization completes", function()
        local entered, release = {}, {}
        local initializing = false
        local h = harness({
            manual_start = true,
            session_init = function()
                initializing = true
                skynet.wakeup(entered)
                skynet.wait(release)
            end,
        })
        skynet.fork(function()
            h.CMD.start(h.start_conf)
        end)
        if not initializing then
            skynet.wait(entered)
        end
        t.expect(h.loaded_handler).to.equal(h.handler)
        local result
        skynet.fork(function()
            result = table.pack(h.CMD.bind_session(7, "gate", GATE, 2))
        end)
        skynet.sleep(1)
        t.expect(result).to.be_nil()
        t.expect(next(h.bound)).to.be_nil()
        skynet.wakeup(release)
        while not result do
            skynet.sleep(1)
        end
        t.expect(result).to.equal(table.pack(errcode.OK, "nonce-2"))
    end)

    t.it("wakes queued and later requests with the initialization failure", function()
        local h = harness({
            manual_start = true,
            before_require = function(name)
                if name == "entity_handler.role" then
                    error("handler initialization failed")
                end
            end,
        })
        local replies = {}
        skynet.fork(function()
            replies.bind = table.pack(pcall(h.CMD.bind_session, 7, "gate", GATE, 1))
        end)
        skynet.fork(function()
            replies.call = table.pack(pcall(h.CMD.entity_call, 7, "change", "invalid"))
        end)
        skynet.sleep(1)
        t.expect(function()
            h.CMD.start(h.start_conf)
        end).to
            .throw("handler initialization failed")
        while not replies.bind or not replies.call do
            skynet.sleep(1)
        end
        for _, result in pairs(replies) do
            t.expect(result[1]).to.equal(false)
            t.expect(result[2]).to.match("handler initialization failed")
        end
        t.expect(function()
            h.CMD.activate(7)
        end).to
            .throw("handler initialization failed")
        t.expect(next(h.bound)).to.be_nil()
        t.expect(h.events).to.equal({})
    end)
end)

t.describe("entity_agent serialized ingress", function()
    t.it("checks membership inside the entity queue before delivering a shared broadcast packet", function()
        local h = harness()
        h.entity.channels = { team = 2 }
        local done = false
        local original_push = h.CMD.channel_push
        original_push({ { id = 7, token = 1 } }, "team", "OLD")
        skynet.sleep(1)
        t.expect(h.pushed).to.be_nil()
        skynet.fork(function()
            h.mgr:with_entity(7, function()
                original_push({ { id = 7, token = 2 } }, "team", "SHARED")
                skynet.sleep(2)
                t.expect(h.pushed).to.be_nil()
                h.entity.channels.team = nil
            end)
            done = true
        end)
        while not done do
            skynet.sleep(1)
        end
        skynet.sleep(1)
        t.expect(h.pushed).to.be_nil()
        h.entity.channels.team = 3
        original_push({ { id = 7, token = 3 } }, "team", "CURRENT")
        skynet.sleep(1)
        t.expect(h.pushed.packet).to.equal("CURRENT")
        t.expect(h.pushed.entity).to.equal(h.entity)
    end)

    t.it("runs RPC handlers through the entity gate and preserves multiple return values", function()
        local h = harness()
        t.expect(table.pack(h.CMD.entity_call(7, "change", "new"))).to.equal({ true, "new", nil, 3, n = 4 })
        t.expect(h.entity.data.name).to.equal("new")
        h.with_entity_error = "no lease"
        t.expect(table.pack(h.CMD.entity_call(7, "change", "ignored"))).to.equal({ false, "no lease", n = 2 })
        t.expect(h.entity.data.name).to.equal("new")
    end)

    t.it("serializes concurrent entity_call and entity_send handlers for one entity", function()
        local h = harness()
        h.pause_handler = true
        local done = 0
        skynet.fork(function()
            h.CMD.entity_call(7, "change", "first")
            done = done + 1
        end)
        skynet.sleep(1)
        skynet.fork(function()
            h.CMD.entity_send(7, "change", "second")
            done = done + 1
        end)
        for _ = 1, 30 do
            if done == 2 then
                break
            end
            skynet.sleep(1)
        end
        t.expect(done).to.equal(2)
        t.expect(h.events).to.equal({ "handler-start", "handler-end", "handler-start", "handler-end" })
        t.expect(h.entity.data.name).to.equal("second")
    end)

    t.it("does not bind a session while a handler owns the entity gate", function()
        local h = harness()
        h.pause_handler = true
        local done = 0
        skynet.fork(function()
            h.CMD.entity_call(7, "change", "first")
            done = done + 1
        end)
        skynet.sleep(1)
        skynet.fork(function()
            t.expect(h.CMD.bind_session(7, "gate1", GATE, 9)).to.equal(errcode.OK)
            done = done + 1
        end)
        skynet.sleep(1)
        t.expect(h.bound["gate1/9"]).to.be_nil()
        for _ = 1, 30 do
            if done == 2 then
                break
            end
            skynet.sleep(1)
        end
        t.expect(done).to.equal(2)
        t.expect(h.events).to.equal({ "handler-start", "handler-end", "bind", "on_bind:gate1/9" })
    end)

    t.it("wakes ordered persistent delivery instead of executing or acknowledging inline", function()
        local h = harness()
        t.expect(h.CMD.__deliver_reliable(7, 11, "missing", { "ignored" })).to.equal(true)
        t.expect(h.deliveries).to.equal(1)
        t.expect(h.events).to.equal({})
        h.deliver_ok = false
        h.deliver_error = "persistence failed"
        t.expect(h.CMD.__deliver_reliable(7)).to.equal(false)
        t.expect(h.deliveries).to.equal(2)
    end)

    t.it("binds new sessions on the current owner without unloading its state", function()
        local h = harness()
        h.with_entity_error = "etcd unavailable"
        t.expect(h.CMD.bind_session(7, "gate1", GATE, 9)).to.equal(errcode.LOCK_FAILED)
        t.expect(h.cluster_call).to.be_nil()
        h.with_entity_error = "lock held"
        t.expect(h.CMD.bind_session(7, "gate1", GATE, 9)).to.equal(errcode.LOCK_FAILED)
        h.with_entity_owner = "node-b"
        h.remote_reply = table.pack(true, errcode.OK, "new-nonce")
        t.expect(table.pack(h.CMD.bind_session(7, "gate1", GATE, 9))).to.equal({ errcode.OK, "new-nonce", n = 2 })
        t.expect(h.cluster_call).to
            .equal({ "node-b", ".entity_agent:role:1", "bind_session_loaded", 7, "gate1", GATE, 9 })
        t.expect(h.bound["gate1/9"]).to.be_nil()
        h.cluster_error = "node down"
        t.expect(h.CMD.bind_session(7, "gate1", GATE, 9)).to.equal(errcode.LOCK_FAILED)
        t.expect(h.events).to.equal({})
    end)

    t.it("bind_session reports SESSION_CLOSED when the gate already dropped the connection", function()
        local h = harness()
        h.session_bind_result = false
        t.expect(h.CMD.bind_session(7, "gate1", GATE, 9)).to.equal(errcode.SESSION_CLOSED)
        t.expect(h.bound["gate1/9"]).to.be_nil()
    end)

    t.it("bind_session kicks the previous session when a role relogs on a new connection", function()
        local h = harness()
        t.expect(h.CMD.bind_session(7, "gate1", GATE, 9)).to.equal(errcode.OK)
        t.expect(h.CMD.bind_session(7, "gate1", GATE, 10)).to.equal(errcode.OK)
        -- 旧会话被解绑并踢掉，新会话生效
        t.expect(h.bound["gate1/9"]).to.be_nil()
        t.expect(h.bound["gate1/10"]).to.equal(h.entity)
        t.expect(h.entity.session.key).to.equal("gate1/10")
        t.expect(h.events).to.equal({ "bind", "on_bind:gate1/9", "unbind", "kick", "bind", "on_bind:gate1/10" })
    end)

    t.it("resume_session replays the backlog before telling the handler, and rotates the credential", function()
        local h = harness()
        h.CMD.bind_session(7, "gate1", GATE, 9)
        h.events = {}
        local code, nonce, sent = h.CMD.resume_session(7, "gate2", ".gate_ws", 5, "nonce-9", 3)
        t.expect(code).to.equal(errcode.OK)
        t.expect(nonce).to.equal("nonce-5")
        t.expect(sent).to.equal(42)
        t.expect(h.resume_args).to.equal({ nonce = "nonce-9", recv = 3, owner = ".entity_agent:role:1" })
        -- 重放必须排在 on_resume_client 之前：回调里推的新包要跟在旧包后面
        t.expect(h.events).to.equal({ "resume", "replay", "on_resume:gate2/5" })
        t.expect(h.bound["gate1/9"]).to.be_nil()
        t.expect(h.bound["gate2/5"]).to.equal(h.entity)
    end)

    t.it("resume_session passes the session layer's refusal through untouched", function()
        local h = harness()
        h.CMD.bind_session(7, "gate1", GATE, 9)
        h.events = {}
        h.session_resume_code = errcode.AUTH_FAILED
        t.expect(h.CMD.resume_session(7, "gate2", ".gate_ws", 5, "wrong", 0)).to.equal(errcode.AUTH_FAILED)
        t.expect(h.events).to.equal({})
        t.expect(h.bound["gate1/9"]).to.equal(h.entity)
    end)

    -- 续接绝不加载实体：不验 token、不查库，能触发加载就等于开放一个无认证的接口
    t.it("resume_session refuses rather than load an entity that is no longer in memory", function()
        local h = harness()
        h.lease_expired = true
        t.expect(h.CMD.resume_session(7, "gate1", GATE, 9, "nonce-9", 0)).to.equal(errcode.ENTITY_NOT_FOUND)
        t.expect(h.events).to.equal({})
    end)

    t.it("does not forward to itself when its previous process still holds the lock", function()
        local h = harness()
        h.with_entity_error = "lock held"
        h.with_entity_owner = "node-a"
        t.expect(h.CMD.bind_session(7, "gate1", GATE, 9)).to.equal(errcode.LOCK_FAILED)
        t.expect(h.cluster_calls).to.equal(0)
    end)

    t.it("reports a missing entity instead of a lock failure", function()
        local h = harness()
        h.with_entity_error = "not found"
        t.expect(h.CMD.bind_session(7, "gate1", GATE, 9)).to.equal(errcode.ENTITY_NOT_FOUND)
    end)

    t.it("forwards a call to the node holding the lock instead of taking the entity", function()
        -- 集群成员变化后路由指到了这里，但实体还在上一个节点上：转过去执行，不卸载
        local h = harness()
        h.with_entity_error = "lock held"
        h.with_entity_owner = "node-b"
        h.remote_reply = table.pack(true, "remote")
        t.expect(table.pack(h.CMD.entity_call(7, "change", "new"))).to.equal({ true, "remote", n = 2 })
        t.expect(h.cluster_call).to
            .equal({ "node-b", ".entity_agent:role:1", "entity_call_loaded", 7, "change", "new" })
        t.expect(h.cluster_calls).to.equal(1)
        t.expect(h.events).to.equal({})
        t.expect(h.entity.data.name).to.equal("before")
    end)

    t.it("runs locally once more when the holder has already unloaded the entity", function()
        local h = harness()
        h.with_entity_error = "lock held"
        h.with_entity_owner = "node-b"
        h.release_clears_lock = true
        h.remote_reply = table.pack(false, "not loaded")
        t.expect(table.pack(h.CMD.entity_call(7, "change", "new"))).to.equal({ true, "new", nil, 3, n = 4 })
        t.expect(h.cluster_calls).to.equal(1)
        t.expect(h.entity.data.name).to.equal("new")
    end)

    t.it("gives up after one forward so two nodes cannot bounce a request", function()
        local h = harness()
        h.with_entity_error = "lock held"
        h.with_entity_owner = "node-b"
        h.remote_reply = table.pack(false, "not loaded")
        t.expect(table.pack(h.CMD.entity_call(7, "change", "new"))).to.equal({ false, "lock held", n = 2 })
        t.expect(h.cluster_calls).to.equal(1)
        t.expect(h.entity.data.name).to.equal("before")
    end)

    t.it("raises a failed forward instead of retrying it locally", function()
        -- 分不清是没送到还是对方 handler 执行到一半，重试可能让副作用发生两次
        local h = harness()
        h.with_entity_error = "lock held"
        h.with_entity_owner = "node-b"
        h.cluster_error = "node down"
        t.expect(function()
            h.CMD.entity_call(7, "change", "new")
        end).to
            .throw("node down")
        t.expect(h.cluster_calls).to.equal(1)
        t.expect(h.entity.data.name).to.equal("before")
    end)

    t.it("does not forward without an owner, to itself, or for other failures", function()
        local h = harness()
        h.with_entity_error = "lock held"
        t.expect(table.pack(h.CMD.entity_call(7, "change", "new"))).to.equal({ false, "lock held", n = 2 })
        h.with_entity_owner = "node-a"
        t.expect(table.pack(h.CMD.entity_call(7, "change", "new"))).to.equal({ false, "lock held", n = 2 })
        h.with_entity_error = "entity lease expired"
        h.with_entity_owner = "node-b"
        t.expect(table.pack(h.CMD.entity_call(7, "change", "new"))).to.equal({ false, "entity lease expired", n = 2 })
        t.expect(h.cluster_calls).to.equal(0)
    end)

    t.it("entity_send is forwarded the same way", function()
        local h = harness()
        h.with_entity_error = "lock held"
        h.with_entity_owner = "node-b"
        h.CMD.entity_send(7, "change", "sent")
        t.expect(h.cluster_call).to
            .equal({ "node-b", ".entity_agent:role:1", "entity_call_loaded", 7, "change", "sent" })
        t.expect(h.events).to.equal({})
    end)

    t.it("forwarded calls only touch an entity that is already loaded", function()
        local h = harness()
        t.expect(table.pack(h.CMD.entity_call_loaded(7, "change", "fwd"))).to.equal({ true, "fwd", nil, 3, n = 4 })
        h.lease_expired = true
        t.expect(table.pack(h.CMD.entity_call_loaded(7, "change", "late"))).to.equal({ false, "expired", n = 2 })
        t.expect(h.entity.data.name).to.equal("fwd")
    end)

    t.it("wakes reliable delivery on the node holding the lock", function()
        local h = harness()
        h.with_entity_error = "lock held"
        h.with_entity_owner = "node-b"
        t.expect(h.CMD.__deliver_reliable(7)).to.equal(true)
        t.expect(h.cluster_call).to.equal({ "node-b", ".entity_agent:role:1", "deliver_reliable_loaded", 7 })
        h.with_entity_error = nil
        t.expect(h.CMD.deliver_reliable_loaded(7)).to.equal(true)
        t.expect(h.deliver_opts).to.equal({ loaded_only = true })
    end)

    t.it("activate loads an entity and reports why it could not", function()
        local h = harness()
        t.expect(table.pack(h.CMD.activate(7))).to.equal({ true, nil, n = 2 })
        h.ensure_error = "lock held"
        t.expect(table.pack(h.CMD.activate(7))).to.equal({ false, "lock held", n = 2 })
    end)

    t.it("does not return internal entity objects when creating a memory entity", function()
        local h = harness()
        t.expect(table.pack(h.CMD.create_entity(7, { score = 5 }))).to.equal({ true, n = 1 })
        t.expect(h.initial).to.equal({ score = 5 })
        h.create_error = "lock held"
        h.create_owner = "node-b"
        t.expect(table.pack(h.CMD.create_entity(7))).to.equal({ false, "lock held", "node-b", n = 3 })
    end)

    t.it("shutdown unloads every entity and reports what is left", function()
        local h = harness()
        h.unload_remaining = 2
        t.expect(h.CMD.shutdown()).to.equal(2)
        -- 还有实体没卸掉时锁租约必须留着，它们落库、解锁都要用
        t.expect(h.lock_closed).to.be_nil()
        h.unload_remaining = 0
        t.expect(h.CMD.shutdown()).to.equal(0)
        t.expect(h.lock_closed).to.equal(1)
        t.expect(h.events).to.equal({ "unload_all", "unload_all" })
    end)

    t.it("session_closed respects the entity gate and unbinds an expired session", function()
        local h = harness()
        t.expect(h.CMD.bind_session(7, "gate1", GATE, 9)).to.equal(errcode.OK)
        h.CMD.session_closed("gate1", 9)
        t.expect(h.bound["gate1/9"]).to.be_nil()
        t.expect(h.events[#h.events]).to.equal("on_unbind")
        h.CMD.bind_session(7, "gate1", GATE, 10)
        h.lease_expired = true
        h.CMD.session_closed("gate1", 10)
        t.expect(h.bound["gate1/10"]).to.be_nil()
        t.expect(h.events[#h.events]).to.equal("unbind")
    end)

    t.it("propagates local unload success or failure", function()
        local h = harness()
        h.unload_ok = false
        t.expect(h.CMD.unload_entity(7)).to.equal(false)
        h.unload_ok = true
        t.expect(h.CMD.unload_entity(7)).to.equal(true)
    end)
end)

t.describe("entity_agent module loading", function()
    local MODULES = {
        { name = "bag", init = true, request = true },
        { name = "mail", init = false, request = true },
        { name = "note", init = true, request = false },
    }

    local function sources()
        return {
            ["modules.bag"] = { new = function() end },
            ["modules.bag.request"] = { use = function() end },
            ["modules.mail.request"] = { read = function() end },
            ["modules.note"] = { new = function() end },
        }
    end

    -- 心跳、续接这类传输层协议也注册成 "login.*"，和业务模块走同一条分发路径
    local LOGIN_MODULE = { name = "login", request = { ping = true } }

    local function without_login(registered)
        local out = {}
        for _, entry in ipairs(registered) do
            if entry.name ~= "login" then
                out[#out + 1] = entry
            end
        end
        return out
    end

    t.it("registers exactly the request modules that exist on disk, plus the transport protocols", function()
        local src = sources()
        local h = harness({ modules = MODULES, module_sources = src })
        t.expect(#h.registered_modules).to.equal(3)
        t.expect(h.registered_modules[3].name).to.equal(LOGIN_MODULE.name)
        t.expect(without_login(h.registered_modules)).to.equal({
            { name = "bag", request = src["modules.bag.request"] },
            { name = "mail", request = src["modules.mail.request"] },
        })
        t.expect(h.module_order).to.equal({ "bag", "note" })
    end)

    t.it("loads an explicitly configured handler from a shared namespace", function()
        local custom = { handlers = {} }
        local h = harness({
            type_config = { handler = "game.entities.role.handler" },
            module_sources = { ["game.entities.role.handler"] = custom },
        })
        t.expect(h.loaded_handler).to.equal(custom)
    end)

    t.it("only keeps init modules that expose new", function()
        local h = harness({
            modules = {
                { name = "bag", init = true, request = false },
                { name = "plain", init = true, request = false },
            },
            module_sources = {
                ["modules.bag"] = { new = function() end },
                ["modules.plain"] = { helper = function() end },
            },
        })
        t.expect(without_login(h.registered_modules)).to.equal({})
    end)

    -- 回归：路径配错时 require 失败必须炸掉启动。
    -- 以前这里是 pcall 吞掉的，结果协议一个都没注册，客户端只能看到超时。
    t.it("fails agent start when a request module cannot be loaded", function()
        local src = sources()
        src["modules.mail.request"] = nil
        local h = harness({ modules = MODULES, module_sources = src, manual_start = true })
        t.expect(function()
            h.CMD.start(h.start_conf)
        end).to
            .throw("modules.mail.request")
        t.expect(h.registered_modules).to.equal({ { name = "bag", request = src["modules.bag.request"] } })
    end)

    t.it("fails agent start when an init module cannot be loaded", function()
        local src = sources()
        src["modules.bag"] = nil
        local h = harness({ modules = MODULES, module_sources = src, manual_start = true })
        t.expect(function()
            h.CMD.start(h.start_conf)
        end).to
            .throw("modules.bag")
    end)

    t.it("rejects a request module that does not return a table", function()
        local src = sources()
        src["modules.mail.request"] = function() end
        local h = harness({ modules = MODULES, module_sources = src, manual_start = true })
        t.expect(function()
            h.CMD.start(h.start_conf)
        end).to
            .throw("modules%.mail%.request must return a table")
    end)
end)
