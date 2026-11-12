local t = require "skytest"
local fs = require "skyext.util.fs"
local lfs = require "lfs"
local source = fs.join(os.getenv("SKYTEST_ENGINE_ROOT") or lfs.currentdir(), "lualib/skyext/gate_limits.lua")

t.describe("gateway slow connections", function()
    t.it("interprets Skynet warnings as KiB and closes at the configured threshold", function()
        local limit, closed = 2 * 1024 * 1024, {}
        local modules = {
            ["skyext.config"] = {
                get_number = function()
                    return limit
                end,
            },
            ["skyext.log"] = { warn = function() end },
        }
        local limits = assert(loadfile(
            source,
            "t",
            setmetatable({
                require = function(name)
                    return assert(modules[name])
                end,
            }, { __index = _G })
        ))()
        local function close(fd)
            closed[#closed + 1] = fd
        end
        t.expect(limits.warning(7, 0, close)).to.equal(false)
        t.expect(limits.warning(7, 1024, close)).to.equal(false)
        t.expect(limits.warning(7, 2048, close)).to.equal(true)
        t.expect(closed).to.equal({ 7 })
        limit = 1024
        t.expect(pcall(limits.validate)).to.equal(false)
    end)
end)
