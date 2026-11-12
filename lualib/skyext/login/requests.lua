local client = require "skyext.login.client"
local router = require "skyext.entity.router"
local errcode = require "skyext.errcode"
local config = require "skyext.config"
local sproto_api = require "skyext.sproto_api"

local M = {}
local adapter

local function entity_type()
    return assert(config.get("login_entity_type"), "login_entity_type is required")
end

local function node()
    return assert(config.get("cluster_node_name"), "cluster_node_name is required")
end

function M:login(fd, connection)
    if config.get_boolean("proto_checksum_enable") and self.proto_checksum ~= sproto_api.get_sproto_info().checksum then
        return { code = errcode.PROTO_CHECKSUM }
    end
    if math.type(self.rid) ~= "integer" or self.rid <= 0 then
        return { code = errcode.PARAM_ERROR }
    end
    if not adapter then
        adapter = require(assert(config.get("login_handler"), "login_handler is required"))
        assert(type(adapter.authorize) == "function", "login_handler.authorize is required")
    end
    local code = adapter.authorize(self, connection)
    if code ~= errcode.OK then
        return { code = assert(code, "authorize must return an error code") }
    end
    if client.get_obj(fd) ~= connection then
        return { code = errcode.PARAM_ERROR }
    end
    local bound, nonce = router.bind_session(entity_type(), self.rid, node(), connection.gate, fd)
    if bound ~= errcode.OK then
        return { code = bound }
    end
    client.unbind(fd)
    return { code = errcode.OK, rid = self.rid, nonce = nonce }
end

function M:resume(fd, connection)
    if math.type(self.rid) ~= "integer" or self.rid <= 0 then
        return { code = errcode.PARAM_ERROR }
    end
    local code, nonce, sent =
        router.resume_session(entity_type(), self.rid, node(), connection.gate, fd, self.nonce, self.recv)
    if code ~= errcode.OK then
        return { code = code }
    end
    client.unbind(fd)
    return { code = code, nonce = nonce, sent = sent }
end

function M.ping()
    return { sent = 0 }
end

return M
