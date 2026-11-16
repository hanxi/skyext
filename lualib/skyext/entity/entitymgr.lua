local skynet = require "skynet"
local storage = require "skyext.entity.storage"
local types = require "skyext.entity.types"
local entity_modules = require "skyext.entity.modules"
local delivery = require "skyext.entity.delivery"
local distributed_lock = require "skyext.distributed_lock"
local timer = require "skyext.timer"
local log = require "skyext.log"
local config = require "skyext.config"
local queue = require "skynet.queue"

local M = {}
M.__index = M

-- with_loaded_entity 在实体没加载（或已失效）时返回的原因，f 没有执行。
-- 转发方据此判断可以安全地换个地方重试
M.NOT_LOADED = "entity not loaded or lease expired"

-- 卸载失败后的重试间隔（秒），可按实体类型用 unload_retry_delay 覆盖
local UNLOAD_RETRY_DELAY = 5
-- 退避上限，避免数据库/etcd 长时间故障时持续重试刷日志
local UNLOAD_RETRY_MAX_DELAY = 300
-- 失租后把脏数据接回来的尝试次数上限。退避累计远超租约 TTL 仍然拿不到锁，
-- 说明实体已经被别的节点接管，对方正基于库里的数据在工作，这份内存改动
-- 再接回去就是拿旧状态覆盖新状态，只能丢。
local DIRTY_RECOVERY_MAX_ATTEMPTS = 8
-- 停服时同时在卸载的实体数。每个卸载都要写一次库、删一次锁，串行做几千个实体会很久
local SHUTDOWN_CONCURRENCY = 16

function M.new(type_name, type_config, handler, data_modules, module_order)
    local self = setmetatable({
        type_name = type_name,
        type_config = type_config,
        storage = storage.new(type_config),
        handler = handler,
        modules = entity_modules.new(data_modules, module_order),
        entities = {},
        gates = {},
    }, M)
    self.delivery = delivery.new(self)
    return self
end

local function make_lock_value()
    return assert(config.get("cluster_node_name"), "cluster_node_name is not configured")
end

-- 实体对象上的方法，handler 和数据模块里用 entity:every(...) 这样调用
local entity_methods = {}
local entity_mt = { __index = entity_methods }

-- 重复定时器：每隔 sec 秒在实体的串行队列里执行一次 fn(entity)。
-- 同名定时器会替换旧的；实体卸载、失租后自动停止；不会延长实体寿命（不重置闲置卸载计时）
function entity_methods:every(name, sec, fn)
    self.entity_mgr:_arm_timer(self, name, sec, fn, true)
end

-- 一次性定时器，语义同 every
function entity_methods:after(name, sec, fn)
    self.entity_mgr:_arm_timer(self, name, sec, fn, false)
end

function entity_methods:save()
    assert(self.entity_mgr.storage.persistent, "memory entities cannot be saved")
    if self.invalid or not distributed_lock.is_valid(self.handle) then
        return false
    end
    return self.entity_mgr.storage.save(self.id)
end

function entity_methods:operation(key, input, callback)
    local operations = require "skyext.entity.operations"
    local result, repeated = operations.run(self, key, input, callback)
    local state = self.data[self.entity_mgr.type_config.operations_field]
    if state.pending_count > 0 and not self.timers["operations-ready"] then
        -- run has confirmed the commit. Coalesce dispatch on this entity's
        -- queue without holding the caller through downstream storage I/O.
        -- Periodic flush and offline scanning still recover failed/lost wakes.
        self:after("operations-ready", 0.01, function(active)
            operations.flush(active)
        end)
    end
    return result, repeated
end

function entity_methods:cancel_timer(name)
    self.entity_mgr:_cancel_timer(self, name)
end

function M:_cancel_timer(entity, name)
    local slot = entity.timers[name]
    if not slot then
        return
    end
    entity.timers[name] = nil
    if slot.obj then
        slot.obj:cancel()
    end
end

function M:_cancel_all_timers(entity)
    for name in pairs(entity.timers) do
        self:_cancel_timer(entity, name)
    end
end

function M:_arm_timer(entity, name, sec, fn, repeating)
    assert(type(name) == "string", "entity timer needs a name")
    assert(type(sec) == "number" and sec > 0, "entity timer interval must be positive")
    self:_cancel_timer(entity, name)
    local slot = {}
    entity.timers[name] = slot
    local label = string.format("entity_timer:%s:%s:%s", self.type_name, tostring(entity.id), name)
    local function fire()
        slot.obj = nil
        if entity.timers[name] ~= slot then
            return
        end
        -- 走 with_loaded_entity：和请求、消息投递一样串行，并且实体没了或失租就不执行
        local ok, ran = pcall(self.with_loaded_entity, self, entity.id, function(active)
            if active == entity then
                fn(active)
            end
        end)
        if not ok then
            log.error("entity timer failed", "type", self.type_name, "id", entity.id, "timer", name, "err", ran)
        end
        if entity.timers[name] ~= slot then
            -- 回调里取消或换掉了这个定时器
            return
        end
        if (ok and not ran) or not repeating then
            entity.timers[name] = nil
            return
        end
        slot.obj = timer.timeout(label, sec, fire)
    end
    slot.obj = timer.timeout(label, sec, fire)
end

function M:_start_unload_timer(entity)
    if self.type_config.resident then
        -- 常驻实体（全局单例之类）不因闲置卸载，只在停服、失租时离开内存
        return
    end
    local delay = self.type_config.unload_delay or 600
    if entity.unload_timer then
        entity.unload_timer:cancel()
    end
    entity.unload_timer = timer.timeout("entity_unload:" .. tostring(entity.id), delay, function()
        entity.unload_timer = nil
        self:unload(entity.id)
    end)
end

function M:_cancel_unload_timer(entity)
    if entity.unload_timer then
        entity.unload_timer:cancel()
        entity.unload_timer = nil
    end
end

function M:_cancel_unload_retry(entity)
    if entity.unload_retry then
        entity.unload_retry:cancel()
        entity.unload_retry = nil
    end
end

-- 卸载中途失败时安排重试：实体已经处于半卸载状态，必须由重试把它彻底卸载掉，
-- 否则 unloading 会永久挂住，实体既不服务请求也不释放锁。
function M:_schedule_unload_retry(entity)
    if entity.unload_retry or self.entities[entity.id] ~= entity then
        return
    end
    local base = self.type_config.unload_retry_delay or UNLOAD_RETRY_DELAY
    local attempts = (entity.unload_retries or 0) + 1
    entity.unload_retries = attempts
    local delay = math.min(base * (1 << math.min(attempts - 1, 6)), UNLOAD_RETRY_MAX_DELAY)
    entity.unload_retry = timer.timeout("entity_unload_retry:" .. tostring(entity.id), delay, function()
        entity.unload_retry = nil
        if not self:unload(entity.id) then
            log.warn("entity unload retry failed", "type", self.type_name, "id", entity.id)
        end
    end)
end

-- 实体不再能服务请求时断开客户端，避免客户端继续向半卸载/失效的实体发请求
function M:_kick_client(entity, reason)
    local current = entity.session
    if not current then
        return
    end
    skynet.fork(function()
        local session = require "skyext.entity.session"
        local ok, err = pcall(session.unbind_kick, current.key, entity)
        if not ok then
            log.error(
                "failed to disconnect entity",
                "type",
                self.type_name,
                "id",
                entity.id,
                "reason",
                reason,
                "err",
                err
            )
        end
    end)
end

function M:_forget_entity(entity)
    if entity.channels then
        require("skyext.channel").detach(entity)
    end
    self:_cancel_all_timers(entity)
    self:_cancel_unload_timer(entity)
    self.delivery:cancel(entity)
    self:_cancel_unload_retry(entity)
    if self.entities[entity.id] == entity then
        self.entities[entity.id] = nil
    end
end

function M:_with_gate(entity_id, f)
    local gate = self.gates[entity_id]
    if not gate then
        gate = { run = queue(), users = 0 }
        self.gates[entity_id] = gate
    end
    gate.users = gate.users + 1
    local result = table.pack(pcall(gate.run, f))
    gate.users = gate.users - 1
    if gate.users == 0 then
        self.gates[entity_id] = nil
    end
    if not result[1] then
        error(result[2], 0)
    end
    return table.unpack(result, 2, result.n)
end

function M:_on_lock_expired(entity_id, handle)
    local entity = self.entities[entity_id]
    if not entity or entity.handle ~= handle or entity.invalid then
        return
    end
    entity.invalid = true
    self:_cancel_all_timers(entity)
    self:_cancel_unload_timer(entity)
    self.delivery:cancel(entity)
    self:_cancel_unload_retry(entity)
    self:_kick_client(entity, "lease lost")
    log.error("entity quarantined after lease loss", "type", self.type_name, "id", entity_id)
    skynet.fork(function()
        self:unload(entity_id)
    end)
end

function M:_ensure_loaded(entity_id, initial)
    local entity = self.entities[entity_id]
    if entity then
        if entity.invalid or not distributed_lock.is_valid(entity.handle) then
            self:_on_lock_expired(entity_id, entity.handle)
            return false, "entity lease expired"
        end
        if entity.unloading then
            return false, "entity unloading"
        end
        self:touch(entity_id)
        return true, entity
    end

    if self.closing then
        return false, "node shutting down"
    end

    local lock_key = types.lock_key(self.type_name, entity_id)
    local ok, handle, owner = distributed_lock.try_lock(lock_key, make_lock_value(), function(expired)
        self:_on_lock_expired(entity_id, expired)
    end)
    if not ok then
        return false, handle, owner
    end

    local loaded, data, err = pcall(self.storage.load, entity_id, handle, initial)
    if not loaded or not data or not distributed_lock.is_valid(handle) then
        local reason
        if not loaded then
            reason = data
        elseif not data then
            reason = err or "entity load failed"
        else
            -- 数据读上来了但租约没了：dbmgr 里的缓存必须回收，否则定时保存会带着失效租约重试
            reason = "lease expired during load"
            if not self.storage.discard_clean(entity_id, handle) then
                log.error("loaded entity cache retained after lease loss", "type", self.type_name, "id", entity_id)
            end
        end
        if distributed_lock.is_valid(handle) then
            distributed_lock.unlock(lock_key, handle)
        end
        if reason == "not found" then
            -- 未开启自动创建，且没有可加载的状态，由调用方处理缺失。
            return false, reason
        end
        log.error("entity load failed", "type", self.type_name, "id", entity_id, "err", reason)
        return false, reason
    end

    entity = setmetatable({
        type_name = self.type_name,
        id = entity_id,
        data = data,
        entity_mgr = self,
        handle = handle,
        timers = {},
    }, entity_mt)
    self.entities[entity_id] = entity

    local initialized, init_err = xpcall(function()
        if self.type_config.operations_field then
            require("skyext.entity.operations").validate(entity)
        end
        self.modules:init(entity)
        local hooks_ok, hook_err = self.modules:load(entity)
        assert(hooks_ok, hook_err)
        if self.handler.on_load then
            self.handler.on_load(entity)
        end
    end, debug.traceback)
    if not initialized or not distributed_lock.is_valid(handle) then
        local reason = init_err or "lease expired during initialization"
        log.error("entity initialization failed", "type", self.type_name, "id", entity_id, "err", reason)
        -- handler.on_load 没有跑完，对应的 handler.on_unload 不能执行；
        -- 但 on_load 已经成功的数据模块必须补跑 on_unload（见 modules:unload）。
        -- 其余交给统一的卸载流程：租约还在就落库后解锁，租约没了就只丢弃干净缓存，
        -- 失败则保持 unloading 并重试
        entity.init_failed = true
        if not self:_unload_entity(entity) then
            log.error("entity retained after failed initialization", "type", self.type_name, "id", entity_id)
        end
        return false, reason
    end

    if self.type_config.operations_field then
        require("skyext.entity.operations").start(entity)
    end
    self:_start_unload_timer(entity)
    self.delivery:start(entity_id)
    log.info("entity loaded", "type", self.type_name, "id", entity_id, "fence", handle.fence)
    return true, entity
end

-- 显式创建内存实体；普通调用不会让已经销毁的临时实体重新出现。
function M:create(entity_id, initial)
    if self.storage.persistent then
        return false, "explicit create requires memory storage"
    end
    assert(initial == nil or type(initial) == "table", "initial entity data must be a table")
    return self:_with_gate(entity_id, function()
        if self.entities[entity_id] then
            return false, "entity already exists"
        end
        return self:_ensure_loaded(entity_id, initial or {})
    end)
end

function M:ensure_loaded(entity_id)
    return self:_with_gate(entity_id, function()
        return self:_ensure_loaded(entity_id)
    end)
end

function M:with_entity(entity_id, f)
    return self:_with_gate(entity_id, function()
        -- 第三个返回值是锁的当前持有节点：路由随集群成员搬家后，调用方要靠它
        -- 找到上一个 owner 转发调用
        local ok, entity, owner = self:_ensure_loaded(entity_id)
        if not ok then
            return false, entity, owner
        end
        local result = table.pack(pcall(f, entity))
        if entity.invalid or not distributed_lock.is_valid(entity.handle) then
            self:_on_lock_expired(entity_id, entity.handle)
            return false, "entity lease expired during handler"
        end
        if not result[1] then
            error(result[2], 0)
        end
        return true, table.unpack(result, 2, result.n)
    end)
end

function M:with_loaded_entity(entity_id, f)
    return self:_with_gate(entity_id, function()
        local entity = self:get(entity_id)
        if not entity then
            return false, M.NOT_LOADED
        end
        local result = table.pack(pcall(f, entity))
        if not distributed_lock.is_valid(entity.handle) then
            self:_on_lock_expired(entity_id, entity.handle)
            return false, "entity lease expired during handler"
        end
        if not result[1] then
            error(result[2], 0)
        end
        return true, table.unpack(result, 2, result.n)
    end)
end

-- 卸载中途失败：钩子可能已经拆掉了部分状态，实体必须继续拒绝请求，
-- 同时断开客户端并安排重试，直到卸载真正完成
function M:_abort_unload(entity, reason)
    self:_kick_client(entity, reason)
    self:_schedule_unload_retry(entity)
end

-- 失租时内存里还有没落库的改动。先把条目从回存轮上摘掉止血，再重新抢一次锁，
-- 拿到新 fence 之后由 dbmgr 判断这份改动还能不能接回去（见 dbmgr.recover）。
--
-- 不管走哪条路，实体最终都必须离开内存。以前这里一发现缓存是脏的就直接返回 false，
-- 实体会永远留在 entities 里：它不服务任何请求，却让后续 ensure_loaded 恒定失败，
-- 同时还挂在回存轮上每一轮刷一条写入被拒的日志，只能靠重启进程清掉。
function M:_recover_dirty(entity)
    local entity_id = entity.id
    self.storage.quarantine(entity_id, entity.handle)

    local attempts = (entity.recovery_attempts or 0) + 1
    entity.recovery_attempts = attempts

    local function give_up(reason, detail)
        log.error(
            "dirty entity changes discarded",
            "type",
            self.type_name,
            "id",
            entity_id,
            "attempts",
            attempts,
            "reason",
            reason,
            "detail",
            detail
        )
        self.storage.discard(entity_id, entity.handle)
        self:_forget_entity(entity)
        return true
    end

    local lock_key = types.lock_key(self.type_name, entity_id)
    local locked, handle = distributed_lock.try_lock(lock_key, make_lock_value(), function(expired)
        self:_on_lock_expired(entity_id, expired)
    end)
    if not locked then
        if attempts >= DIRTY_RECOVERY_MAX_ATTEMPTS then
            return give_up("lock unreachable", handle)
        end
        log.warn("dirty entity recovery deferred", "type", self.type_name, "id", entity_id, "err", handle)
        self:_abort_unload(entity, "recovery lock unavailable")
        return false
    end

    local recovered, reason, detail = self.storage.recover(entity_id, entity.handle, handle)
    if recovered then
        -- 改动已经在新租约下落库，dbmgr 缓存也清掉了，只剩释放这把新锁
        entity.handle = handle
        entity.invalid = nil
        entity.storage_unloaded = true
        log.info("dirty entity recovered", "type", self.type_name, "id", entity_id, "fence", handle.fence)
        return self:_release_lock(entity)
    end

    distributed_lock.unlock(lock_key, handle)
    if reason == "superseded" then
        -- 版本号对不上的细节 dbmgr 已经记过，这里只负责把实体清出内存
        log.error("dirty entity discarded after takeover", "type", self.type_name, "id", entity_id)
        self:_forget_entity(entity)
        return true
    end
    if reason == "cache replaced" then
        -- 缓存已经不归这个实体了，没有东西需要恢复
        self:_forget_entity(entity)
        return true
    end
    if attempts >= DIRTY_RECOVERY_MAX_ATTEMPTS then
        return give_up(reason, detail)
    end
    log.warn(
        "dirty entity recovery failed",
        "type",
        self.type_name,
        "id",
        entity_id,
        "reason",
        reason,
        "detail",
        detail
    )
    self:_abort_unload(entity, "recovery failed")
    return false
end

-- 存储卸载已经完成，只剩释放锁。失败时必须保留实体（handle 不能丢），
-- 否则没有人能再去释放这把锁。
function M:_release_lock(entity)
    local entity_id = entity.id
    self:_kick_client(entity, "entity unloaded")
    if not distributed_lock.is_valid(entity.handle) then
        -- 租约已经失效，key 会随租约被 etcd 回收，这里再持有实体没有意义，
        -- 存储卸载已经完成，直接丢掉内存对象即可
        log.error("entity storage unloaded but lease was lost before release", "type", self.type_name, "id", entity_id)
        self:_forget_entity(entity)
        return true
    end
    if not distributed_lock.unlock(types.lock_key(self.type_name, entity_id), entity.handle) then
        log.error("entity storage unloaded but lock release was not confirmed", "type", self.type_name, "id", entity_id)
        self:_schedule_unload_retry(entity)
        return false
    end
    self:_forget_entity(entity)
    log.info("entity unloaded", "type", self.type_name, "id", entity_id)
    return true
end

-- 卸载实体本体，调用者必须已经持有该实体的 gate
function M:_unload_entity(entity)
    local entity_id = entity.id
    self:_cancel_all_timers(entity)
    self:_cancel_unload_timer(entity)
    self.delivery:cancel(entity)
    self:_cancel_unload_retry(entity)
    entity.unloading = true

    if entity.storage_unloaded then
        -- 上一次存储卸载已经完成，只需要补上释放锁，不能重复跑钩子和存储操作
        return self:_release_lock(entity)
    end

    if entity.invalid or not distributed_lock.is_valid(entity.handle) then
        entity.invalid = true
        self:_kick_client(entity, "lease lost")
        -- 干净的缓存直接丢掉就行，库里已经是最新的
        if self.storage.discard_clean(entity_id, entity.handle) then
            self:_forget_entity(entity)
            return true
        end
        return self:_recover_dirty(entity)
    end

    if not entity.unload_hooks_run then
        local init_failed = entity.init_failed
        local hooks_ok, hooks_err = xpcall(function()
            if not init_failed and self.handler.on_unload and not entity.handler_unloaded then
                self.handler.on_unload(entity)
                entity.handler_unloaded = true
            end
            local modules_ok, module_err = self.modules:unload(entity, init_failed)
            assert(modules_ok, module_err)
        end, debug.traceback)
        if not hooks_ok then
            log.error("entity unload hook failed", "type", self.type_name, "id", entity_id, "err", hooks_err)
            self:_abort_unload(entity, "unload hook failed")
            return false
        end
        entity.unload_hooks_run = true
    end

    if not self.storage.unload(entity_id) then
        log.error("entity save failed on unload", "type", self.type_name, "id", entity_id)
        self:_abort_unload(entity, "persistence failed")
        return false
    end
    entity.storage_unloaded = true
    return self:_release_lock(entity)
end

function M:unload(entity_id)
    return self:_with_gate(entity_id, function()
        local entity = self.entities[entity_id]
        if not entity then
            return true
        end
        return self:_unload_entity(entity)
    end)
end

function M:count()
    local n = 0
    for _ in pairs(self.entities) do
        n = n + 1
    end
    return n
end

-- 停服：从此不再加载新实体，并把已加载的实体全部卸载（落库、释放锁、断开客户端）。
-- 可以重复调用，卸载失败的实体留给下一次。返回还留在内存里的实体数
function M:unload_all()
    self.closing = true
    local ids = {}
    for id in pairs(self.entities) do
        ids[#ids + 1] = id
    end
    local next_index = 0
    local running = 0
    local waiter = {}
    local function worker()
        while true do
            next_index = next_index + 1
            local id = ids[next_index]
            if not id then
                break
            end
            local ok, err = pcall(self.unload, self, id)
            if not ok then
                log.error("entity unload failed during shutdown", "type", self.type_name, "id", id, "err", err)
            end
        end
        running = running - 1
        if running == 0 then
            skynet.wakeup(waiter)
        end
    end
    local workers = math.min(SHUTDOWN_CONCURRENCY, #ids)
    if workers > 0 then
        running = workers
        for _ = 1, workers do
            skynet.fork(worker)
        end
        skynet.wait(waiter)
    end
    return self:count()
end

function M:touch(entity_id)
    local entity = self.entities[entity_id]
    if
        entity
        and not entity.invalid
        and not entity.unloading
        and distributed_lock.is_valid(entity.handle)
        and not entity.session
    then
        self:_start_unload_timer(entity)
    end
end

function M:get(entity_id)
    local entity = self.entities[entity_id]
    if entity and not entity.invalid and not entity.unloading and distributed_lock.is_valid(entity.handle) then
        return entity
    end
end

return M
