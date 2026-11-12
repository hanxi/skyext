local t = require "skytest"
local fs = require "skyext.util.fs"
local lfs = require "lfs"
local source = fs.join(os.getenv("SKYTEST_ENGINE_ROOT") or lfs.currentdir(), "service/entity_delivery_worker.lua")

local function harness(operations)
    local h = { targets = { 7, 8 }, poked = {}, flushed = {}, cursors = {}, indexes = 0 }
    local noop = function() end
    local modules = {
        skynet = {
            start = function(fn)
                h.boot = fn
            end,
            register = noop,
            fork = function(fn)
                fn()
            end,
        },
        ["skyext.entity.types"] = {
            get = function()
                return { operations_field = operations and "operations", id_field = "rid" }
            end,
        },
        ["skyext.entity.router"] = {
            poke_reliable = function(_, id)
                if h.fail_wakeup == id then
                    error("node unavailable")
                end
                h.poked[#h.poked + 1] = id
                return true
            end,
            recover_operations = function(_, id)
                h.flushed[#h.flushed + 1] = id
            end,
        },
        ["skyext.entity.reliable_msg"] = {
            ensure_indexes = function()
                h.indexes = h.indexes + 1
            end,
            pending_targets = function(_, cursor)
                h.cursors[#h.cursors + 1] = cursor or false
                if h.fail_scan then
                    error("queue unavailable")
                end
                return h.targets, h.next_cursor
            end,
        },
        ["skyext.entity.operation_store"] = {
            ensure_indexes = function()
                h.archives = true
            end,
        },
        ["skyext.mongo_conn"] = {
            get_collection = function()
                return {
                    find_many = function()
                        return { { rid = 9 } }
                    end,
                }
            end,
        },
        ["skyext.timer"] = {
            repeat_delayed = function(_, _, fn)
                h.tick = fn
                return {
                    cancel = function()
                        h.cancelled = true
                    end,
                }
            end,
        },
        ["skyext.cmd_api"] = {
            dispatch = function(cmd)
                h.cmd = cmd
            end,
        },
        ["skyext.node_shutdown_api"] = { add_hook = noop },
        ["skyext.log"] = { warn = noop },
    }
    assert(loadfile(
        source,
        "t",
        setmetatable({
            require = function(name)
                return assert(modules[name], name)
            end,
        }, { __index = _G })
    ))("member")
    return h
end

t.describe("durable delivery recovery", function()
    t.it("recovers queue messages for a persistent type without an operations field", function()
        local h = harness(false)
        h.boot()
        t.expect(h.poked).to.equal({ 7, 8 })
        t.expect(h.flushed).to.equal({})
        t.expect(h.archives).to.be_nil()
        t.expect(h.indexes).to.equal(1)
    end)

    t.it("continues past an unavailable target and revisits it on the next sweep", function()
        local h = harness(true)
        h.fail_wakeup = 7
        h.boot()
        t.expect(h.poked).to.equal({ 8 })
        t.expect(h.flushed).to.equal({ 9 })
        h.fail_wakeup = nil
        h.tick()
        t.expect(h.poked).to.equal({ 8, 7, 8 })
    end)

    t.it("keeps outbox recovery running while the queue scan is unavailable", function()
        local h = harness(true)
        h.fail_scan = true
        h.boot()
        t.expect(h.poked).to.equal({})
        t.expect(h.flushed).to.equal({ 9 })
        h.fail_scan = false
        h.next_cursor = 8
        h.tick()
        h.next_cursor = nil
        h.tick()
        h.tick()
        t.expect(h.cursors).to.equal({ false, false, 8, false })
        t.expect(h.archives).to.equal(true)
    end)

    t.it("stops recovery before entity draining", function()
        local h = harness(true)
        h.boot()
        t.expect(h.cmd.stop()).to.equal(true)
        h.tick()
        t.expect(h.cancelled).to.equal(true)
        t.expect(h.poked).to.equal({ 7, 8 })
        t.expect(h.flushed).to.equal({ 9 })
    end)
end)
