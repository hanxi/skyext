-- 游戏只提供身份、角色归属及准入规则。
local jwt = require "jwt"
local role_db_api = require "role_db_api"
local realm = require "skyext.realm"
local errcode = require "errcode"

local M = {}

function M.authorize(request)
    local identity = jwt.verify_login(request.token)
    if not identity then
        return errcode.TOKEN_ERROR
    end
    if not realm.server(request.server) then
        return errcode.SERVER_NOT_EXIST
    end
    if not role_db_api.has_role(request.rid, identity.account, request.server) then
        return errcode.ROLE_NOT_EXIST
    end
    return errcode.OK
end

return M
