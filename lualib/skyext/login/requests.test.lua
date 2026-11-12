local t = require "skytest"
local fs = require "skyext.util.fs"
local lfs = require "lfs"
local errcode = require "skyext.errcode"
local source = fs.join(os.getenv("SKYTEST_ENGINE_ROOT") or lfs.currentdir(), "lualib/skyext/login/requests.lua")

local function harness()
    local h = { bound = 0, resumed = 0, authorized = 0, unbound = 0 }
    h.connection = { gate = ".gate_tcp" }
    h.config = { login_entity_type = "member", login_handler = "fixture.authorize", cluster_node_name = "world1" }
    local imports = {
        ["skyext.config"] = {
            get = function(key)
                return h.config[key]
            end,
            get_boolean = function(key)
                return h.config[key]
            end,
        },
        ["skyext.login.client"] = {
            get_obj = function()
                return h.connection
            end,
            unbind = function()
                h.unbound = h.unbound + 1
            end,
        },
        ["skyext.sproto_api"] = {
            get_sproto_info = function()
                return { checksum = "schema" }
            end,
        },
        ["skyext.entity.router"] = {
            bind_session = function(type_name, id, node, gate, fd)
                t.expect({ type_name, id, node, gate, fd }).to.equal({ "member", 7, "world1", ".gate_tcp", 9 })
                h.bound = h.bound + 1
                return h.bind_code or errcode.OK, "nonce"
            end,
            resume_session = function()
                h.resumed = h.resumed + 1
                return errcode.OK, "rotated", 3
            end,
        },
        ["fixture.authorize"] = {
            authorize = function()
                h.authorized = h.authorized + 1
                return h.auth_code or errcode.OK
            end,
        },
    }
    local env = setmetatable({
        require = function(name)
            return imports[name] or require(name)
        end,
    }, { __index = _G })
    h.requests = assert(loadfile(source, "t", env))()
    return h
end

t.describe("pluggable login", function()
    t.it("authorizes through the game and transfers only a successful binding", function()
        local h = harness()
        local result = h.requests.login({ rid = 7 }, 9, h.connection)
        t.expect(result).to.equal({ code = 0, rid = 7, nonce = "nonce" })
        t.expect({ h.authorized, h.bound, h.unbound }).to.equal({ 1, 1, 1 })
    end)
    t.it("rejects checksum and authentication failures before binding", function()
        local h = harness()
        h.config.proto_checksum_enable = true
        t.expect(h.requests.login({ rid = 7, proto_checksum = "other" }, 9, h.connection).code).to
            .equal(errcode.PROTO_CHECKSUM)
        t.expect(h.authorized).to.equal(0)
        h.config.proto_checksum_enable = false
        h.auth_code = errcode.AUTH_FAILED
        t.expect(h.requests.login({ rid = 7 }, 9, h.connection).code).to.equal(errcode.AUTH_FAILED)
        t.expect(h.bound).to.equal(0)
    end)
    t.it("does not invoke game authentication during resumption", function()
        local h = harness()
        t.expect(h.requests.resume({ rid = 7 }, 9, h.connection)).to.equal({ code = 0, nonce = "rotated", sent = 3 })
        t.expect(h.authorized).to.equal(0)
        t.expect(h.resumed).to.equal(1)
    end)
end)
