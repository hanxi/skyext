local skynet = require "skynet"
local cluster = require "skynet.cluster"
local cmd_api = require "skyext.cmd_api"
local types = require "skyext.entity.types"
local entitymgr_mod = require "skyext.entity.entitymgr"
local distributed_lock = require "skyext.distributed_lock"
local log = require "skyext.log"
local errcode = require "skyext.errcode"
local config = require "skyext.config"

local type_name, agent_index = ...
agent_index = tonumber(agent_index)

local type_config = types.get(type_name)
local handler
local entitymgr
local session
local g_data_modules = {}

local CMD = {}
local start_state = "pending"
local start_error
local start_waiters = {}

local function await_start()
    if start_state == "pending" or start_state == "starting" then
        local co = coroutine.running()
        start_waiters[#start_waiters + 1] = co
        skynet.wait(co)
    end
    assert(start_state == "ready", start_error or "entity agent not ready")
end

local function module_names(modules)
    local names = {}
    for i, mod in ipairs(modules) do
        names[i] = mod.name
    end
    return names
end

local g_self_node
local function self_node()
    if not g_self_node then
        g_self_node = config.get("cluster_node_name")
    end
    return g_self_node
end

local function agent_name(entity_id)
    return types.format_agent_service_name(type_name, types.calc_agent_index(type_name, entity_id))
end

-- 本服务的注册名，网关按它转发这条会话之后的上行包
local function self_service_name()
    return types.format_agent_service_name(type_name, agent_index)
end

-- 本地执行失败是因为锁在另一个节点手里时，返回那个节点。
-- 持锁的是本节点名，说明是上一次进程留下的租约还没过期，转给自己没有意义，只能等它过期
local function remote_holder(result)
    if result[1] or result[2] ~= "lock held" then
        return nil
    end
    local holder = result[3]
    if not holder or holder == self_node() then
        return nil
    end
    return holder
end

-- 粘性路由：路由跟着集群成员走，节点进出后实体的目标节点会变，但已经加载的实体
-- 还留在上一个节点上。这时把请求转给持锁节点执行，而不是让它卸载——卸载会把在线
-- 玩家踢下线，两边成员视图不一致时实体还会被来回搬。实体在旧节点自然卸载后，
-- 下一次加载才落到新节点。
--
-- run_local 返回 true, ... 或 false, reason, owner；forward_cmd 在持锁节点上只处理
-- 已加载的实体，没加载时回 NOT_LOADED，表示什么都没执行，可以回到本地再试一次。
-- 转发本身抛错时不能重试：分不清是没送到，还是对方的 handler 执行到一半出错了。
-- 返回打包的结果，以及转发出错时的错误
local function sticky(entity_id, run_local, forward_cmd, args)
    local result = table.pack(run_local())
    local holder = remote_holder(result)
    if not holder then
        return result
    end
    local called, forwarded = pcall(function()
        return table.pack(
            cluster.call(holder, agent_name(entity_id), forward_cmd, entity_id, table.unpack(args, 1, args.n))
        )
    end)
    if not called then
        log.warn("entity forward failed", "type", type_name, "id", entity_id, "holder", holder, "err", forwarded)
        return nil, forwarded
    end
    if forwarded[1] or forwarded[2] ~= entitymgr_mod.NOT_LOADED then
        return forwarded
    end
    -- 持锁节点已经卸掉了实体，锁多半已经空出来
    return table.pack(run_local())
end

local function handler_of(cmd)
    local handler_func = handler.handlers[cmd]
    if not handler_func then
        error(string.format("unknown entity command: %s.%s", type_name, cmd))
    end
    return handler_func
end

-- 返回 true, handler 的返回值... 或 false, reason（实体不可用，handler 没有执行）。
-- handler 抛错照常抛给调用方
function CMD.entity_call(entity_id, cmd, ...)
    local handler_func = handler_of(cmd)
    local args = table.pack(...)
    local result, forward_err = sticky(entity_id, function()
        return entitymgr:with_entity(entity_id, function(entity)
            return handler_func(entity, table.unpack(args, 1, args.n))
        end)
    end, "entity_call_loaded", table.pack(cmd, ...))
    if not result then
        error(forward_err, 0)
    end
    if not result[1] then
        return false, result[2]
    end
    return table.unpack(result, 1, result.n)
end

-- 持锁节点上执行转发过来的请求：只用已经加载的实体，绝不为它加载
function CMD.entity_call_loaded(entity_id, cmd, ...)
    local handler_func = handler_of(cmd)
    local args = table.pack(...)
    return entitymgr:with_loaded_entity(entity_id, function(entity)
        return handler_func(entity, table.unpack(args, 1, args.n))
    end)
end

function CMD.entity_send(entity_id, cmd, ...)
    local handler_func = handler.handlers[cmd]
    if not handler_func then
        log.error("unknown entity command", "type", type_name, "cmd", cmd)
        return
    end
    local args = table.pack(...)
    local ok, result, forward_err = pcall(sticky, entity_id, function()
        return entitymgr:with_entity(entity_id, function(entity)
            handler_func(entity, table.unpack(args, 1, args.n))
        end)
    end, "entity_call_loaded", table.pack(cmd, ...))
    if not ok then
        log.error("entity_send handler failed", "type", type_name, "id", entity_id, "cmd", cmd, "err", result)
    elseif not result then
        log.error("entity_send forward failed", "type", type_name, "id", entity_id, "cmd", cmd, "err", forward_err)
    elseif not result[1] then
        log.error("entity_send failed", "type", type_name, "id", entity_id, "cmd", cmd, "err", result[2])
    end
end

function CMD.__deliver_reliable(entity_id)
    local result, forward_err = sticky(entity_id, function()
        return entitymgr.delivery:pending(entity_id)
    end, "deliver_reliable_loaded", table.pack())
    if not result or not result[1] then
        -- 消息已经落库，实体下次加载或投递重试时会补上
        log.warn(
            "reliable delivery deferred",
            "type",
            type_name,
            "id",
            entity_id,
            "err",
            result and result[2] or forward_err
        )
        return false
    end
    return true
end

function CMD.deliver_reliable_loaded(entity_id)
    return entitymgr.delivery:pending(entity_id, { loaded_only = true })
end

local function flush_operations(entity)
    return require("skyext.entity.operations").flush(entity)
end

function CMD.flush_operations(entity_id)
    return sticky(entity_id, function()
        return entitymgr:with_entity(entity_id, flush_operations)
    end, "flush_operations_loaded", table.pack())
end

function CMD.flush_operations_loaded(entity_id)
    return entitymgr:with_loaded_entity(entity_id, flush_operations)
end

-- 主动加载一个实体（常驻实体的预加载用）。返回 true，或 false, reason
function CMD.activate(entity_id)
    local ok, reason = entitymgr:ensure_loaded(entity_id)
    return ok == true, ok ~= true and reason or nil
end

function CMD.unload_entity(entity_id)
    return entitymgr:unload(entity_id)
end

function CMD.create_entity(entity_id, initial)
    local ok, result, owner = entitymgr:create(entity_id, initial)
    if not ok then
        return false, result, owner
    end
    return true
end

-- 停服：不再加载新实体，卸载全部已加载的实体。返回还没卸掉的数量，调用方可以再调一次。
-- 卸干净之后本服务不再加锁。锁键真正从 etcd 消失是在 node_shutdown 撤销节点租约时，
-- 这里不撤——租约是节点级的，本节点别的服务还挂在上面。
function CMD.shutdown()
    local remaining = entitymgr:unload_all()
    if remaining == 0 then
        distributed_lock.shutdown()
    end
    return remaining
end

-- 新会话在实际持有实体的节点绑定，重新登录只替换连接，不搬迁实体状态。
local function bind_client(entity, gate_node, gate_service, fd)
    local key = session.key(gate_node, fd)
    local old = entity.session
    if old and old.key ~= key then
        session.unbind_kick(old.key, entity)
    end
    local ok, nonce = session.bind(gate_node, gate_service, fd, entity, self_service_name())
    if not ok then
        return errcode.SESSION_CLOSED
    end
    if handler.on_bind_client then
        handler.on_bind_client(entity, key)
    end
    return errcode.OK, nonce
end

function CMD.bind_session_loaded(entity_id, gate_node, gate_service, fd)
    return entitymgr:with_loaded_entity(entity_id, function(entity)
        return bind_client(entity, gate_node, gate_service, fd)
    end)
end

-- 返回错误码和下发给客户端的续接凭据。所有存储类型共用粘性路由。
function CMD.bind_session(entity_id, gate_node, gate_service, fd)
    local result, err = sticky(entity_id, function()
        return entitymgr:with_entity(entity_id, function(entity)
            return bind_client(entity, gate_node, gate_service, fd)
        end)
    end, "bind_session_loaded", table.pack(gate_node, gate_service, fd))
    if not result or not result[1] then
        local reason = result and result[2] or err
        if reason == "not found" then
            return errcode.ENTITY_NOT_FOUND
        end
        log.error("bind_session failed", "type", type_name, "id", entity_id, "err", reason)
        return errcode.LOCK_FAILED
    end
    return table.unpack(result, 2, result.n)
end

-- 断线后把一条新连接接回原来的会话。和 bind_session 的区别是**绝不加载实体**：
-- 续接不验 token、不查库，能触发加载就等于开放一个无认证的接口。实体不在内存里意味着
-- 会话状态早已不存在，续接本来也必然失败，这不是额外限制。
-- 返回错误码、轮换后的新凭据、服务端已发出的包数
function CMD.resume_session(entity_id, gate_node, gate_service, fd, nonce, recv)
    if not session then
        -- 这类实体根本没启用会话层，不是"实体不存在"
        return errcode.RESUME_UNAVAILABLE
    end
    local ok, code, new_nonce, sent = entitymgr:with_loaded_entity(entity_id, function(entity)
        local c, n, s = session.resume(gate_node, gate_service, fd, entity, self_service_name(), nonce, recv)
        if c ~= errcode.OK then
            return c
        end
        -- 先重放再回调。on_resume_client 里业务多半会推一些状态，这些新包必须排在
        -- 重放的旧包后面，否则客户端的收包顺序和计数就对不上了
        session.replay(entity)
        if handler.on_resume_client then
            handler.on_resume_client(entity, entity.session.key)
        end
        return c, n, s
    end)
    if not ok then
        return errcode.ENTITY_NOT_FOUND
    end
    return code, new_nonce, sent
end

-- gate 转发来的上行包
function CMD.client_msg(gate_node, fd, data)
    if not session then
        return
    end
    require("skyext.sproto_api").dispatch_message(session.key(gate_node, fd), data)
end

-- gate 上的连接断开了
function CMD.session_closed(gate_node, fd)
    if not session then
        return
    end
    local key = session.key(gate_node, fd)
    local entity = session.get_entity(key)
    if not entity then
        return
    end
    local ok = entitymgr:with_loaded_entity(entity.id, function(active)
        if active ~= entity or session.get_entity(key) ~= active then
            return
        end
        session.unbind(key)
        if handler.on_unbind_client then
            handler.on_unbind_client(active)
        end
    end)
    if not ok and session.get_entity(key) == entity then
        session.unbind(key)
    end
end

-- 广播仍走实体串行队列与会话发送收口，保留下行计数和断线重放。
function CMD.channel_push(members, key, packet)
    if not session then
        return
    end
    for _, member in ipairs(members) do
        skynet.fork(function()
            local ok, err = pcall(entitymgr.with_loaded_entity, entitymgr, member.id, function(entity)
                if entity.channels and entity.channels[key] == member.token then
                    session.push_encoded(entity, packet)
                end
            end)
            if not ok then
                log.warn("channel push failed", "id", member.id, "err", err)
            end
        end)
    end
end

local function initialize(conf)
    local modules_path = conf.modules_path
    local data_order = {}

    -- conf.modules 是 entity_agentmgr 扫磁盘得到的，文件一定存在。
    -- 这里不能吞 require 失败：漏掉一个 request 模块，它的所有协议都不会注册，
    -- 客户端发过来的包会被 skynet 当未知协议丢掉，两端都没有日志，只剩超时。
    for _, mod in ipairs(conf.modules) do
        local mod_path = modules_path .. "." .. mod.name

        if mod.init then
            local data_mod = require(mod_path)
            if type(data_mod) == "table" and data_mod.new then
                g_data_modules[mod.name] = data_mod
                data_order[#data_order + 1] = mod.name
            end
        end

        if mod.request and type_config.client_enabled then
            local request = require(mod_path .. ".request")
            assert(type(request) == "table", mod_path .. ".request must return a table")
            local sproto_api = require "skyext.sproto_api"
            sproto_api.register_module(mod.name, session, request)
        end
    end

    handler = require(assert(type_config.handler, "entity type needs a handler: " .. type_name))
    assert(type(handler) == "table" and type(handler.handlers) == "table", "entity handler needs a handlers table")
    entitymgr = entitymgr_mod.new(type_name, type_config, handler, g_data_modules, data_order)

    if session then
        -- 心跳这类传输层协议也注册成 "login.*"：会话绑定之后上行包由网关直接转给实体，
        -- 登录服务再也看不到这条连接，两份同名注册在不同进程角色里，不冲突
        require("skyext.sproto_api").register_module("login", session, session.cmds)
        session.init(entitymgr)
    end

    log.info("entity_agent started", "type", type_name, "index", agent_index, "modules", module_names(conf.modules))
end

function CMD.start(conf)
    assert(start_state == "pending", "entity agent already started")
    start_state = "starting"
    local ok, err = xpcall(initialize, debug.traceback, conf)
    start_state = ok and "ready" or "failed"
    start_error = err
    local waiters = start_waiters
    start_waiters = {}
    for _, co in ipairs(waiters) do
        skynet.wakeup(co)
    end
    if not ok then
        error(err, 0)
    end
end

skynet.start(function()
    skynet.register(types.format_agent_service_name(type_name, agent_index))

    if type_config.client_enabled then
        session = require "skyext.entity.session"
    end

    -- Registration precedes start, and module/session initialization can yield.
    -- Requests may already arrive through configured placement fallback. Wait
    -- for the complete initialization, without serializing ready entities.
    for command, f in pairs(CMD) do
        if command ~= "start" then
            CMD[command] = function(...)
                await_start()
                return f(...)
            end
        end
    end
    cmd_api.dispatch(CMD)
end)
