-- 节点主程序使用独立入口，不参与普通服务名称解析。
local skynet = require "skynet"
local entry = assert(skynet.getenv("node_entry"), "node_entry is required")
assert(entry:match("^[%w_-]+$"), "invalid node_entry")
local root = assert(skynet.getenv("game_root"), "game_root is required")
assert(loadfile(root .. "nodes/" .. entry .. "/main.lua"))()
