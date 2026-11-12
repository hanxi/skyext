local t = require "skytest"
local crypto = require "crypto"

local function hex(bytes)
    return (bytes:gsub(".", function(byte)
        return string.format("%02x", string.byte(byte))
    end))
end

t.describe("crypto.sha256", function()
    t.it("matches standard empty and short message vectors", function()
        t.expect(hex(crypto.sha256(""))).to.equal("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        t.expect(hex(crypto.sha256("abc"))).to.equal("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    end)

    t.it("handles embedded zero bytes and messages spanning many blocks", function()
        t.expect(hex(crypto.sha256("a\0b"))).to
            .equal("59b271ae1bbcb1d31d41929817f4b16fb439eb4f31520b5ad1d5ce98920a7138")
        t.expect(hex(crypto.sha256(string.rep("a", 1000000)))).to
            .equal("cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    end)

    t.it("returns 32 raw bytes and rejects non-string objects", function()
        t.expect(#crypto.sha256("abc")).to.equal(32)
        t.expect(pcall(crypto.sha256, {})).to.equal(false)
        t.expect(pcall(crypto.sha256, nil)).to.equal(false)
    end)
end)
