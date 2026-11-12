-- 在线文档中的收据在提交确认后归档；归档成功后才从实体移除。
-- 因此实体缓存有界，旧业务键仍可查询，重启不会重新执行已经提交的操作。
local mongo = require "skyext.mongo_conn"
local M = {}

local function collection()
    return mongo.get_collection("entity", "entity_operation_receipt")
end

local function query(entity, key)
    return { entity_type = entity.type_name, entity_id = entity.id, key = key }
end

function M.get(entity, key)
    return collection():find_one(query(entity, key))
end

function M.put(entity, receipt)
    local record = query(entity, receipt.key)
    record.input, record.result = receipt.input, receipt.result
    local ret = collection():find_and_modify({
        query = query(entity, receipt.key),
        update = { ["$setOnInsert"] = record },
        upsert = true,
        new = true,
    })
    local saved = ret and ret.ok == 1 and type(ret.value) == "table" and ret.value
    assert(
        saved and saved.input == receipt.input and saved.result == receipt.result,
        "operation receipt archive failed"
    )
end

function M.ensure_indexes()
    collection():create_index({
        { entity_type = 1 },
        { entity_id = 1 },
        { key = 1 },
        name = "entity_operation_key",
        unique = true,
    })
end

return M
