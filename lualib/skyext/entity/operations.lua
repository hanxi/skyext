local orm = require "orm"
local value = require "skyext.value"

local M = {}
M.MAX_JOURNAL_BYTES = 2 * 1024 * 1024

local function journal_bytes(state)
    local bytes = 0
    for key, receipt in pairs(state.receipts) do
        bytes = bytes + 2 * #key + #receipt.input + #receipt.result + 128
    end
    for key, entry in pairs(state.outbox) do
        bytes = bytes + 2 * #key + #entry.payload + #entry.cmd + #entry.target_type + 256
    end
    return bytes
end
local retryable = {
    __tostring = function(err)
        return err.reason
    end,
}

function M.is_retryable(err)
    return getmetatable(err) == retryable
end

local function infrastructure(f, ...)
    local ok, result = pcall(f, ...)
    if not ok then
        error(setmetatable({ reason = tostring(result) }, retryable), 0)
    end
    return result
end

local function persist(entity)
    if not infrastructure(entity.save, entity) then
        error(setmetatable({ reason = "operation persistence failed; retry with the same key" }, retryable), 0)
    end
end

-- 更新已有 ORM 容器，保持玩法模块持有的嵌套文档引用。
local function apply(target, source)
    local removed = {}
    for key in pairs(target) do
        if source[key] == nil then
            removed[#removed + 1] = key
        end
    end
    table.sort(removed, function(a, b)
        if type(a) == "number" and type(b) == "number" then
            return a > b
        end
        return tostring(a) > tostring(b)
    end)
    for _, key in ipairs(removed) do
        target[key] = nil
    end
    for key, item in pairs(source) do
        if type(item) == "table" and type(target[key]) == "table" then
            apply(target[key], item)
        else
            target[key] = item
        end
    end
end

local function journal(entity)
    assert(entity.entity_mgr.storage.persistent, "operations require persistent storage")
    local field = assert(entity.entity_mgr.type_config.operations_field, "operations_field is required")
    return field, assert(entity.data[field], "operations schema is missing")
end

local function store(entity)
    return entity.entity_mgr.operation_store or require "skyext.entity.operation_store"
end

function M.validate(entity)
    local _, state = journal(entity)
    assert(type(state.receipts) == "table" and type(state.outbox) == "table", "invalid operations schema")
    assert(math.type(state.pending_count) == "integer" and state.pending_count >= 0, "invalid operations pending_count")
end

function M.archive(entity)
    local _, state = journal(entity)
    if not entity:save() then
        return false, "operation persistence failed"
    end
    for key, receipt in pairs(state.receipts) do
        store(entity).put(entity, receipt)
        state.receipts[key] = nil
    end
    return entity:save()
end

function M.flush(entity)
    local _, state = journal(entity)
    if not entity:save() then
        return false, "operation persistence failed"
    end
    for key, entry in pairs(state.outbox) do
        if entity.invalid or not require("skyext.distributed_lock").is_valid(entity.handle) then
            return false, "lease expired"
        end
        require("skyext.entity.router").reliable_send_once(
            key,
            entry.target_type,
            entry.target_id,
            entry.cmd,
            value.decode(entry.payload)
        )
        state.outbox[key] = nil
        state.pending_count = state.pending_count - 1
    end
    return M.archive(entity)
end

function M.run(entity, key, input, callback)
    assert(type(key) == "string" and #key > 0 and #key <= 1100 and not key:find("%z"), "invalid operation key")
    local field, state = journal(entity)
    local fingerprint = value.encode(input)
    local previous = state.receipts[key] or infrastructure(store(entity).get, entity, key)
    if previous then
        assert(previous.input == fingerprint, "operation key reused with different input")
        persist(entity)
        return value.decode(previous.result), true
    end
    local count = 0
    for _ in pairs(state.receipts) do
        count = count + 1
    end
    if
        count >= (entity.entity_mgr.type_config.operation_receipt_limit or 256)
        or journal_bytes(state) >= M.MAX_JOURNAL_BYTES // 2
    then
        if not infrastructure(M.archive, entity) then
            error(setmetatable({ reason = "operation receipt archive unavailable" }, retryable), 0)
        end
    end
    local draft = orm.to_table(entity.data)
    local draft_state = draft[field]
    draft[field] = nil
    local tx = {}
    local effects = 0
    function tx.send(target_type, target_id, cmd, args)
        assert(effects < 64 and draft_state.pending_count < 256, "operation outbox limit reached")
        assert(
            type(target_type) == "string" and math.type(target_id) == "integer" and type(cmd) == "string" and cmd ~= "",
            "invalid target"
        )
        assert(
            require("skyext.entity.types").get(target_type).operations_field,
            "target must configure operations_field"
        )
        effects = effects + 1
        local effect_key = string.format("%s/%d/%s/%d", entity.type_name, entity.id, key, effects)
        assert(#effect_key <= 1024, "operation effect key exceeds 1024 bytes")
        draft_state.outbox[effect_key] = {
            key = effect_key,
            target_type = target_type,
            target_id = target_id,
            cmd = cmd,
            payload = value.encode(args or {}),
        }
        draft_state.pending_count = draft_state.pending_count + 1
    end
    -- 回调只计算草稿；禁止 yield，网络/数据库发送统一由提交后的 outbox 完成。
    local co = coroutine.create(callback)
    local ok, result = coroutine.resume(co, draft, tx, value.decode(fingerprint))
    assert(ok, result)
    if coroutine.status(co) ~= "dead" then
        coroutine.close(co)
        error("operation callback must not yield")
    end
    local encoded = value.encode(result)
    assert(#encoded <= 8192, "operation result exceeds 4 KiB")
    assert(draft[field] == nil, "operation journal is managed by the framework")
    draft[field] = draft_state
    draft_state.receipts[key] = { key = key, result = encoded, input = fingerprint }
    assert(journal_bytes(draft_state) <= M.MAX_JOURNAL_BYTES, "operation journal byte limit reached")
    assert(draft._version == entity.data._version, "operation must not change document version")
    local id_field = entity.entity_mgr.type_config.id_field
    assert(not id_field or draft[id_field] == entity.id, "operation must not change entity id")
    local checked = orm.new(entity.data.__schema, draft)
    apply(entity.data, orm.to_table(checked))
    persist(entity)
    -- 写入确认之后才能派发；发送失败由实体定时器及离线扫描恢复。
    return result, false
end

function M.start(entity)
    entity:every("operations", 5, function(active)
        M.flush(active)
    end)
end

return M
