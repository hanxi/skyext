local t = require "skytest"
local gate = require "config_gate"

t.describe("native configuration publication gate", function()
    t.it("preserves callback results including nil slots", function()
        local result = table.pack(gate.run(function()
            return 7, nil, "ready"
        end))
        t.expect(result.n).to.equal(3)
        t.expect(result[1]).to.equal(7)
        t.expect(result[2]).to.equal(nil)
        t.expect(result[3]).to.equal("ready")
    end)
    t.it("releases after a callback error and preserves the original error object", function()
        local failure = {}
        local ok, err = pcall(gate.run, function()
            error(failure)
        end)
        t.expect(ok).to.equal(false)
        t.expect(err == failure).to.equal(true)
        t.expect(gate.run(function()
            return "released"
        end)).to
            .equal("released")
    end)
    t.it("rejects yields and releases for the next publication", function()
        local co = coroutine.create(function()
            gate.run(function()
                coroutine.yield()
            end)
        end)
        local ok = coroutine.resume(co)
        t.expect(ok).to.equal(false)
        t.expect(gate.run(function()
            return true
        end)).to
            .equal(true)
    end)
end)
