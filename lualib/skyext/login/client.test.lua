local t = require "skytest"
local skynet = require "skynet"
local fs = require "skyext.util.fs"
local lfs = require "lfs"
local source = fs.join(os.getenv("SKYTEST_ENGINE_ROOT") or lfs.currentdir(), "lualib/skyext/login/client.lua")

local function harness()
    local h = { timers = {}, sent = {} }
    local modules = {
        skynet = setmetatable({
            send = function(...)
                h.sent[#h.sent + 1] = { ... }
            end,
        }, { __index = skynet }),
        ["skyext.config"] = {
            get_number = function()
                return 60
            end,
        },
        ["skyext.log"] = { info = function() end, warn = function() end, error = function() end },
        ["skyext.timer"] = {
            timeout = function(_, _, callback)
                local item = {
                    fire = callback,
                    cancel = function(self)
                        self.cancelled = true
                    end,
                }
                h.timers[#h.timers + 1] = item
                return item
            end,
        },
    }
    h.client = assert(loadfile(
        source,
        "t",
        setmetatable({
            require = function(name)
                return modules[name] or require(name)
            end,
        }, { __index = _G })
    ))()
    return h
end

t.describe("login connection lifecycle", function()
    t.it("cancels a completed handshake timeout and ignores a reused descriptor", function()
        local h = harness()
        h.client.new({ fd = 7, gate = ".gate_tcp" })
        h.client.unbind(7)
        t.expect(h.timers[1].cancelled).to.equal(true)
        h.client.new({ fd = 7, gate = ".gate_ws" })
        h.timers[1].fire()
        t.expect(h.sent).to.equal({})
        h.timers[2].fire()
        t.expect(h.sent[1]).to.equal({ ".gate_ws", "lua", "kick", 7 })
        h.client.closed(7)
        t.expect(h.timers[2].cancelled).to.equal(true)
    end)

    t.it("bounds queued handshakes and rejects work after transferring the connection", function()
        local h = harness()
        h.client.new({ fd = 7, gate = ".gate_tcp" })
        local release, entered, finished, executed, rejected = {}, false, 0, 0, 0
        skynet.fork(function()
            h.client.with_request(7, function()
                entered = true
                skynet.wait(release)
                h.client.unbind(7)
            end)
            finished = finished + 1
        end)
        while not entered do
            skynet.sleep(1)
        end
        for _ = 1, 7 do
            skynet.fork(function()
                local ok = h.client.with_request(7, function()
                    executed = executed + 1
                end)
                if ok == false then
                    rejected = rejected + 1
                end
                finished = finished + 1
            end)
        end
        skynet.sleep(1)
        t.expect(h.client.with_request(7, function()
            error("overflow executed")
        end)).to
            .equal(false)
        skynet.wakeup(release)
        while finished < 8 do
            skynet.sleep(1)
        end
        t.expect(executed).to.equal(0)
        t.expect(rejected).to.equal(7)
    end)
end)
