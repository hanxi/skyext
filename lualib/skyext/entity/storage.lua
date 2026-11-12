-- 实体存储适配；生命周期和锁归 entitymgr，MongoDB 缓存与 ORM 归 dbmgr。
local M = {}

function M.new(conf)
    local kind = conf.storage or "mongo"
    if kind == "memory" then
        return {
            persistent = false,
            load = function(id, _, initial)
                if initial == nil and conf.auto_create ~= true then
                    return nil, "not found"
                end
                local data = {}
                for key, value in pairs(initial or {}) do
                    data[key] = value
                end
                data[conf.id_field or "id"] = id
                return data
            end,
            unload = function()
                return true
            end,
            discard_clean = function()
                return true
            end,
        }
    end
    assert(kind == "mongo", "unknown entity storage: " .. tostring(kind))
    -- 内存实体不加载 dbmgr，因此无需 MongoDB 配置或生成的 ORM schema。
    local dbmgr = require "skyext.dbmgr"
    local db, collection, key = conf.db_name, conf.db_coll, conf.id_field
    return {
        persistent = true,
        load = function(id, handle)
            return dbmgr.load(db, collection, key, id, handle, { create = conf.auto_create == true })
        end,
        save = function(id)
            return dbmgr.save(db, collection, key, id)
        end,
        unload = function(id)
            return dbmgr.unload(db, collection, key, id)
        end,
        discard_clean = function(id, handle)
            return dbmgr.discard_clean(db, collection, id, handle)
        end,
        quarantine = function(id, handle)
            return dbmgr.quarantine(db, collection, id, handle)
        end,
        discard = function(id, handle)
            return dbmgr.discard(db, collection, id, handle)
        end,
        recover = function(id, old_handle, handle)
            return dbmgr.recover(db, collection, key, id, old_handle, handle)
        end,
    }
end

return M
