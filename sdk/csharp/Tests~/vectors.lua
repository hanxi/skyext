-- 从仓库根目录：./bin/lua sdk/csharp/Tests~/vectors.lua
package.path = "skynet/lualib/?.lua;" .. package.path
package.cpath = "luaclib/?.so;skynet/luaclib/?.so;" .. package.cpath
local sproto = require "sproto"
local parser = require "sprotoparser"
local root = "sdk/csharp/Tests~/Fixtures/"
local function read(name)
    local f = assert(io.open(root .. name, "rb"))
    local s = f:read("a")
    f:close()
    return s
end
local function write(name, bytes)
    local f = assert(io.open(root .. name, "wb"))
    local hex = bytes:gsub(".", function(c)
        return string.format("%02x", c:byte())
    end)
    f:write(hex)
    f:write("\n")
    f:close()
end
local spb = parser.parse(read("wire.sproto"))
local proto = sproto.new(spb)
local host = proto:host("package")
local pack = host:attach(proto)
local payload = {
    id = math.maxinteger,
    text = "你好 🌍",
    raw = "\0\128\255",
    enabled = true,
    integers = { math.mininteger, -1, 0, math.maxinteger },
    names = { "", "hello", "测试" },
    nested = { id = -2147483649, name = "nested" },
    children = { [7] = { id = 7, name = "seven" } },
    doubles = { -1.25, 0, 1.5 },
    flags = { true, false, true },
    fixed = -12.34,
    values = { alpha = math.maxinteger },
}
local request = pack("echo", payload, 9007199254740993)
local _, _, _, respond = host:dispatch(request)
write("schema.hex", spb)
write("request.hex", request)
write("response.hex", respond(payload))
write("push.hex", pack("notice", payload))

-- Compile the same schema into explicit adapters as well as runtime SPB.
package.path = "./?.lua;lualib/?.lua;lualib/?/init.lua;3rd/sprotodump/?.lua;" .. package.path
local _, build = require("core").gen_trunk({ { read("wire.sproto"), "wire.sproto" } })
local generated = assert(io.open(root .. "Protocol.g.cs", "wb"))
generated:write(require("scripts.lib.client_csharp").render(build))
generated:close()
