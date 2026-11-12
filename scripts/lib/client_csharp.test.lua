local t = require "skytest"
local fs = require "skyext.util.fs"
local lfs = require "lfs"
local engine = fs.absolute(os.getenv("SKYTEST_ENGINE_ROOT") or lfs.currentdir())
package.path = engine .. "/?.lua;" .. engine .. "/3rd/sprotodump/?.lua;" .. package.path
local generator = require "scripts.lib.client_csharp"
local core = require "core"
local function build(text)
    local _, result = core.gen_trunk({ { text, "contract.sproto", "sample" } })
    return result
end

t.describe("C# protocol generation", function()
    t.it("is deterministic and preserves explicit optional int64, binary and keyword fields", function()
        local schema =
            build(".data { id 0 : integer raw 1 : binary fixed 2 : integer(2) } echo 1 { request data response data }")
        local code = generator.render(schema)
        t.expect(code).to.equal(generator.render(schema))
        t.expect(code:find("public long? @id", 1, true) ~= nil).to.equal(true)
        t.expect(code:find("public byte[] @raw", 1, true) ~= nil).to.equal(true)
        t.expect(code:find("public double? @fixed", 1, true) ~= nil).to.equal(true)
        t.expect(code:find('= "sample.echo"', 1, true) ~= nil).to.equal(true)
    end)
    t.it("rejects colliding flattened C# names", function()
        local schema = build(".a_b {} .a { .b {} }")
        t.expect(pcall(generator.render, schema)).to.equal(false)
    end)
    t.it("rejects unsupported nested map arrays instead of generating an incorrect value type", function()
        local schema = build(".entry { key 0 : string value 1 : *integer } .data { entries 0 : *entry() }")
        t.expect(pcall(generator.render, schema)).to.equal(false)
    end)
    t.it("rejects fields colliding with adapter methods", function()
        t.expect(pcall(generator.render, build(".data { ToWire 0 : string }"))).to.equal(false)
    end)
end)
