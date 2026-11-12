local t = require "skytest"
local value = require "skyext.value"

t.describe("persistent values", function()
    t.it("preserves int64, binary, booleans and nested maps deterministically", function()
        local input =
            { id = math.maxinteger, negative = math.mininteger, raw = "\0\255", nested = { false, 1.25 }, empty = {} }
        local encoded = value.encode(input)
        t.expect(value.decode(encoded)).to.equal(input)
        t.expect(value.encode({ b = 2, a = 1 })).to.equal(value.encode({ a = 1, b = 2 }))
    end)
    t.it("rejects cycles and truncated values", function()
        local cyclic = {}
        cyclic.self = cyclic
        t.expect(pcall(value.encode, cyclic)).to.equal(false)
        t.expect(pcall(value.decode, value.encode("abc"):sub(1, -3))).to.equal(false)
        t.expect(pcall(value.decode, "0000")).to.equal(false)
    end)
end)
