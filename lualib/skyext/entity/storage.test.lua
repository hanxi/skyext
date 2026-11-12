local t = require "skytest"
local fs = require "skyext.util.fs"
local lfs = require "lfs"

local root = fs.absolute(os.getenv("SKYTEST_ENGINE_ROOT") or lfs.currentdir())
local source = fs.join(root, "lualib/skyext/entity/storage.lua")

t.describe("entity storage", function()
    t.it("constructs memory entities without loading any database dependency", function()
        local env = setmetatable({
            require = function(name)
                error("unexpected dependency: " .. name)
            end,
        }, { __index = _G })
        local storage = assert(loadfile(source, "t", env))().new({ storage = "memory" })
        t.expect(storage.persistent).to.equal(false)
        t.expect(storage.load(7)).to.be_nil()
        local initial = { value = 42 }
        t.expect(storage.load(7, nil, initial)).to.equal({ id = 7, value = 42 })
        t.expect(initial.id).to.be_nil()
        t.expect(storage.unload(7)).to.equal(true)
        t.expect(storage.load(7)).to.be_nil()
    end)

    t.it("rejects unknown storage types", function()
        local storage = assert(loadfile(source))()
        t.expect(function()
            storage.new({ storage = "invalid" })
        end).to
            .throw("unknown entity storage")
    end)
end)
