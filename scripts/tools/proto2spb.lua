local parse_core = require "core"
local util = require "util"

local files, namespaces = {}, {}
for i, path in ipairs(arg) do
    assert(path:match("%.sproto$"), "invalid protocol file: " .. path)
    local namespace = util.file_basename(path)
    assert(not namespaces[namespace], "duplicate protocol namespace: " .. namespace)
    namespaces[namespace] = true
    files[i] = { util.read_file(path), path, namespace }
end
local trunk, build = parse_core.gen_trunk(files)
require("module.spb")(trunk, build, { outfile = "build/proto/sproto.spb" })
