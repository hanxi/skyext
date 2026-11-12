local M = {}
function M.authorize(request)
    return request.token == "fixture" and 0 or 1
end
return M
