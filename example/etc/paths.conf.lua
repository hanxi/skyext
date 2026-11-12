-- 节点入口由 node_main 显式加载；服务搜索不包含 nodes/?/main.lua。
local node_root = node_entry and (game_root .. "nodes/" .. node_entry .. "/")
luaservice = skyext_root .. "service/?.lua;"
luaservice = luaservice .. skyext_root .. "service/?/main.lua;"
luaservice = luaservice .. skyext_root .. "skynet/service/?.lua;"
luaservice = luaservice .. game_root .. "service/?.lua;"
luaservice = luaservice .. game_root .. "service/?/main.lua;"
if node_root then
    luaservice = luaservice .. node_root .. "?.lua;" .. node_root .. "?/main.lua;"
end

-- Lua 库搜索路径（节点目录 → 游戏库 → 客户端 SDK → 引擎库 → skynet 库）
-- 节点目录优先，支持节点局部模块；公共模块推荐放在游戏 lualib/ 命名空间。
-- entity_types.modules_path 按这里的 Lua 搜索路径查找。
lua_path = ""
if node_root then
    lua_path = node_root .. "?.lua;" .. node_root .. "?/init.lua;"
end
lua_path = lua_path .. game_root .. "lualib/?.lua;"
lua_path = lua_path .. game_root .. "lualib/?/init.lua;"
lua_path = lua_path .. game_root .. "build/lualib/?.lua;"
lua_path = lua_path .. game_root .. "build/lualib/?/init.lua;"
lua_path = lua_path .. skyext_root .. "sdk/lua/?.lua;"
lua_path = lua_path .. skyext_root .. "sdk/lua/?/init.lua;"
lua_path = lua_path .. skyext_root .. "lualib/?.lua;"
lua_path = lua_path .. skyext_root .. "lualib/?/init.lua;"
lua_path = lua_path .. skyext_root .. "skynet/lualib/?.lua;"

-- C 模块搜索路径（游戏 → 引擎 → skynet）
lua_cpath = game_root .. "luaclib/?.so;"
lua_cpath = lua_cpath .. skyext_root .. "luaclib/?.so;"
lua_cpath = lua_cpath .. skyext_root .. "skynet/luaclib/?.so;"

-- C 服务搜索路径（游戏 → 引擎 → skynet）
cpath = game_root .. "cservice/?.so;"
cpath = cpath .. skyext_root .. "cservice/?.so;"
cpath = cpath .. skyext_root .. "skynet/cservice/?.so;"

snax = game_root .. "service/?.lua;"

lualoader = skyext_root .. "lualib/loader.lua"
