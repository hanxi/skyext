local fs = require "skyext.util.fs"
local lfs = require "lfs"

local M = {}

local function directory(path)
    assert(fs.mode(path) == "directory", "not a directory: " .. path)
    return fs.with_dir(path, lfs.currentdir)
end

function M.relative(root, path)
    root = root:gsub("\\", "/"):gsub("/+$", "")
    path = path:gsub("\\", "/"):gsub("/+$", "")
    if path == root then
        return ""
    end
    local prefix = root .. "/"
    if path:sub(1, #prefix) == prefix then
        return path:sub(#prefix + 1)
    end
    return nil
end

-- 不带工程配置时仍运行框架自带 example；显式路径必须存在，避免拼错后运行示例。
function M.context(engine, selected)
    engine = directory(engine)
    local config_path = selected
    if config_path and fs.mode(config_path) == "directory" then
        config_path = fs.join(config_path, "skyext.project.lua")
    elseif not config_path and fs.mode("skyext.project.lua") == "file" then
        config_path = "skyext.project.lua"
    end

    local root, game = engine, fs.join(engine, "example")
    if config_path then
        config_path = fs.absolute(config_path)
        assert(fs.mode(config_path) == "file", "project config not found: " .. config_path)
        root = directory(config_path:match("^(.*)[/\\][^/\\]+$"))
        config_path = fs.join(root, config_path:match("[^/\\]+$"))
        local conf = assert(loadfile(config_path, "t", {}))()
        assert(type(conf) == "table", "project config must return a table")
        assert(type(conf.game) == "string" and conf.game ~= "", "project config needs game directory")
        assert(not conf.game:match("^[/\\]") and not conf.game:match("^%a:"), "game directory must be relative")
        game = directory(fs.join(root, conf.game))
        assert(M.relative(root, game), "game directory must be inside the project")
    end

    return {
        root = root,
        engine = engine,
        game = game,
        project_file = config_path,
        fs = fs,
        process = require "tool_process",
    }
end

return M
