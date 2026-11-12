local source = assert(arg and arg[0], "skyext must be run as a script"):gsub("\\", "/")
local prefix = source:match("^(.*)/scripts/skyext%.lua$") or source:match("^scripts/skyext%.lua$") and "."
assert(prefix, "cannot locate skyext root from " .. source)

package.path = table.concat({
    prefix .. "/?.lua",
    prefix .. "/lualib/?.lua",
    prefix .. "/lualib/?/init.lua",
    prefix .. "/skynet/lualib/?.lua",
    package.path,
}, ";")
package.cpath = table.concat({ prefix .. "/luaclib/?.so", prefix .. "/skynet/luaclib/?.so", package.cpath }, ";")

local commands = {
    test = "test",
    serve = "serve",
    generate = "generate",
    package = "package",
    hotfix = "hotfix",
    cov = "cov",
    schema = "schema",
}

local function usage()
    print([[skyext 工具 (先执行 make build)
用法: ./bin/skyext [--project <目录或配置文件>] <command> [options]
      bin\skyext.bat [--project <目录或配置文件>] <command> [options]
默认读取当前目录的 skyext.project.lua；未配置时使用框架自带 example。

  test [--cov] [--cov-c] [--match TEXT] [--timeout SECS] [targets...]
  serve <node|config>                  启动服务节点
  generate <proto|schema|client csharp>              生成协议或 ORM schema（schema 需要 stylua）
  package game                         打包当前游戏部署包 <game>/skyext.zip
  package framework <platform>         打包平台框架发布包 release-assets/skyext-<platform>.zip
  hotfix refresh <dir>                 刷新热更包（<dir> 相对工程根目录，如 example/hotfix/xxx）
  cov <merge|check|summary|html> ...   覆盖率工具
  schema <check|accept|retired>        对比 ORM schema 与基线，拦下不兼容改动]])
end

local first, selected = 1, nil
if arg[first] == "--project" then
    selected = arg[first + 1]
    if not selected or selected:sub(1, 1) == "-" then
        io.stderr:write("--project 需要目录或配置文件路径\n")
        os.exit(1)
    end
    first = first + 2
end
local command = arg[first]
if not command or command == "-h" or command == "--help" then
    usage()
    return
end

if not commands[command] then
    io.stderr:write("未知命令: " .. command .. "\n")
    usage()
    os.exit(1)
end

local args = {}
for i = first + 1, #arg do
    args[#args + 1] = arg[i]
end

local ok, result = xpcall(function()
    local context = require("scripts.lib.project").context(prefix, selected)
    return require("scripts.commands." .. commands[command])(context, command, args)
end, debug.traceback)
if not ok then
    io.stderr:write(result .. "\n")
    os.exit(1)
end
os.exit(result or 0)
