local t = require "skytest"
local schema = require "game.orm.schema"
local orm = require "orm"
local value = require "skyext.value"
local fs = require "skyext.util.fs"
local lfs = require "lfs"
local source = fs.join(os.getenv("SKYTEST_ENGINE_ROOT") or lfs.currentdir(), "lualib/skyext/entity/operations.lua")
local operations = assert(loadfile(
    source,
    "t",
    setmetatable({
        require = function(name)
            if name == "skyext.entity.types" then
                return {
                    get = function()
                        return { operations_field = "operations" }
                    end,
                }
            end
            return require(name)
        end,
    }, { __index = _G })
))()

local function entity()
    local e = {
        id = 1,
        type_name = "member",
        entity_mgr = { storage = { persistent = true }, type_config = { operations_field = "operations" } },
        data = orm.decode(schema.role, { rid = 1, name = "initial" }),
        saves = 0,
    }
    function e:save()
        self.saves = self.saves + 1
        return not self.fail_save
    end
    local receipts = {}
    e.entity_mgr.operation_store = {
        get = function(_, key)
            return receipts[key]
        end,
        put = function(_, receipt)
            receipts[receipt.key] = { key = receipt.key, input = receipt.input, result = receipt.result }
        end,
    }
    return e
end

t.describe("durable entity operations", function()
    t.it("commits state and outbox together and suppresses duplicate computation", function()
        local e = entity()
        local original = e.data.operations
        local result, duplicate = operations.run(e, "grant:1", {}, function(draft, tx)
            draft.name = "committed"
            tx.send("role", 2, "grant", { math.maxinteger })
            return { accepted = true }
        end)
        t.expect(result.accepted).to.equal(true)
        t.expect(duplicate).to.equal(false)
        t.expect(e.data.name).to.equal("committed")
        t.expect(e.data.operations == original).to.equal(true)
        t.expect(e.data.operations.pending_count).to.equal(1)
        local _, entry = next(orm.to_bson(e.data.operations.outbox))
        t.expect(value.decode(entry.payload)).to.equal({ math.maxinteger })
        local replay, repeated = operations.run(e, "grant:1", {}, function()
            error("must not execute")
        end)
        t.expect(replay).to.equal(result)
        t.expect(repeated).to.equal(true)
    end)
    t.it("leaves the live document untouched when computation throws or yields", function()
        local e = entity()
        local before = orm.to_bson(e.data)
        t.expect(pcall(operations.run, e, "error", {}, function(draft)
            draft.name = "broken"
            error("abort")
        end)).to
            .equal(false)
        t.expect(orm.to_bson(e.data)).to.equal(before)
        t.expect(pcall(operations.run, e, "yield", {}, function(draft)
            draft.name = "suspended"
            coroutine.yield()
        end)).to
            .equal(false)
        t.expect(orm.to_bson(e.data)).to.equal(before)
    end)
    t.it("retries persistence without computing an uncertain commit again", function()
        local e = entity()
        e.fail_save = true
        t.expect(pcall(operations.run, e, "uncertain", {}, function(draft)
            draft.name = "once"
            return 42
        end)).to
            .equal(false)
        e.fail_save = false
        local result, repeated = operations.run(e, "uncertain", {}, function()
            error("must not execute")
        end)
        t.expect(result).to.equal(42)
        t.expect(repeated).to.equal(true)
    end)
    t.it("rejects invalid drafts and journal replacement without touching live state", function()
        local e = entity()
        local before = orm.to_bson(e.data)
        for _, callback in ipairs({
            function(draft)
                draft.coins = "invalid"
            end,
            function(draft)
                draft.operations = {}
            end,
        }) do
            t.expect(pcall(operations.run, e, "invalid", {}, callback)).to.equal(false)
            t.expect(orm.to_bson(e.data)).to.equal(before)
        end
        e.fail_save = true
        local ok, err = pcall(operations.run, e, "retry", {}, function()
            return true
        end)
        t.expect(ok).to.equal(false)
        t.expect(operations.is_retryable(err)).to.equal(true)
    end)
    t.it("rejects oversized outboxes before changing the live document", function()
        local e = entity()
        local before = orm.to_bson(e.data)
        local ok = pcall(operations.run, e, "large", {}, function(draft, tx)
            draft.coins = 1
            for _ = 1, 20 do
                tx.send("role", 2, "grant", { string.rep("x", 65000) })
            end
        end)
        t.expect(ok).to.equal(false)
        t.expect(orm.to_bson(e.data)).to.equal(before)
    end)

    t.it("archives receipts without losing deduplication or bounding lifetime operations", function()
        local e = entity()
        e.entity_mgr.type_config.operation_receipt_limit = 2
        for i = 1, 5 do
            operations.run(e, "change:" .. i, { i }, function(draft)
                draft.coins = draft.coins + 1
                return draft.coins
            end)
        end
        t.expect(e.data.coins).to.equal(5)
        local result, repeated = operations.run(e, "change:1", { 1 }, function()
            error("archived operation must not execute")
        end)
        t.expect(result).to.equal(1)
        t.expect(repeated).to.equal(true)
        t.expect(pcall(operations.run, e, "change:1", { 100 }, function() end)).to.equal(false)
    end)
end)
