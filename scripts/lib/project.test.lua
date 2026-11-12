local t = require "skytest"
local fs = require "skyext.util.fs"
local lfs = require "lfs"
local process = require "tool_process"

local engine = fs.absolute(os.getenv("SKYTEST_ENGINE_ROOT") or lfs.currentdir())
package.path = engine .. "/?.lua;" .. package.path
local project = require "scripts.lib.project"
local package_command = require "scripts.commands.package"
local temporary
local game

local function cli(args, cwd)
    local command = {
        fs.join(engine, "bin", package.config:sub(1, 1) == "\\" and "lua.exe" or "lua"),
        fs.join(engine, "scripts/skyext.lua"),
    }
    for _, value in ipairs(args) do
        command[#command + 1] = value
    end
    return process.run(command, { cwd = cwd or engine, timeout = 20, env = { SKYTEST_COV = "0" } })
end

-- 部署包使用无压缩 ZIP；读取本地文件头，检查实际文件内容。
local function archive_files(path)
    local data = fs.read(path)
    local result = {}
    local offset = 1
    while data:sub(offset, offset + 3) == "PK\3\4" do
        local _, _, method, _, _, _, size, _, name_len, extra_len, next_offset =
            string.unpack("<I2I2I2I2I2I4I4I4I2I2", data, offset + 4)
        assert(method == 0, "expected stored archive")
        local name = data:sub(next_offset, next_offset + name_len - 1)
        local body = next_offset + name_len + extra_len
        result[name] = data:sub(body, body + size - 1)
        offset = body + size
    end
    return result
end

t.describe("independent projects", function()
    t.before_all(function()
        temporary = fs.temporary_dir()
        game = fs.join(temporary, "game data")
        fs.mkdir(fs.join(game, "etc"))
        fs.write(fs.join(temporary, "skyext.project.lua"), 'return { game = "game data" }\n')
        fs.copy(fs.join(engine, "example/etc/paths.conf.lua"), fs.join(game, "etc/paths.conf.lua"))
        fs.write(
            fs.join(game, "etc/smoke.conf.lua"),
            string.format(
                [[
root = "./"
skyext_root = %q
game_root = root .. "game data/"
start = "node_main"
node_entry = "gate"
app_config_loaded = "true"
include "paths.conf.lua"
thread = 2
harbor = 0
bootstrap = "snlua bootstrap"
logservice = "snlua"
logger = "logger"
]],
                engine:gsub("\\", "/") .. "/"
            )
        )
        fs.write(
            fs.join(game, "nodes/gate/main.lua"),
            [[
local skynet = require "skynet"
skynet.start(function()
    assert(require("game.sample").value == 42)
    assert(skynet.newservice("gate"))
    assert(skynet.getenv("game_root") == "./game data/")
    os.exit(0)
end)
]]
        )
        fs.write(fs.join(game, "lualib/game/sample.lua"), "return { value = 42 }\n")
        fs.write(
            fs.join(game, "lualib/game/sample.test.lua"),
            [[
local t = require "skytest"
t.describe("external game", function()
    t.it("loads shared game code", function()
        t.expect(require("game.sample").value).to.equal(42)
        local socket = require "skynet.socket"
        local listener, _, port = socket.listen("127.0.0.1", 0)
        socket.close(listener)
        t.start_skynet({ start = "fixture", env = { fixture_port = port } })
        t.wait_for_port(port)
    end)
end)
]]
        )
        fs.write(
            fs.join(game, "lualib/game/sample.test/fixture.lua"),
            [=[
local skynet = require "skynet"
local socket = require "skynet.socket"
skynet.start(function()
    assert(require("game.sample").value == 42)
    local fd = socket.listen("127.0.0.1", tonumber(skynet.getenv("fixture_port")))
    socket.start(fd, function(client) socket.close(client) end)
end)
]=]
        )
    end)

    t.after_all(function()
        if temporary then
            fs.remove_tree(temporary)
        end
    end)

    t.it("selects an explicit config and discovers it in the working directory", function()
        local explicit = project.context(engine, temporary)
        t.expect(explicit.root).to.equal(temporary)
        t.expect(explicit.game).to.equal(game)
        t.expect(explicit.engine).to.equal(engine)
        local detected = fs.with_dir(temporary, function()
            return project.context(engine)
        end)
        t.expect(detected.root).to.equal(explicit.root)
        t.expect(project.context(engine, fs.join(temporary, "skyext.project.lua")).game).to.equal(game)
    end)

    t.it("rejects a missing config and game directories outside the project", function()
        t.expect(function()
            project.context(engine, fs.join(temporary, "missing"))
        end).to
            .throw("project config not found")
        fs.write(fs.join(temporary, "invalid.lua"), 'return { game = ".." }\n')
        t.expect(function()
            project.context(engine, fs.join(temporary, "invalid.lua"))
        end).to
            .throw("game directory must be inside")
        t.expect(project.relative(temporary, temporary .. "-other")).to.be_nil()
    end)

    t.it("starts a real node from another working directory", function()
        t.expect(cli({ "--project", temporary, "serve", "smoke" })).to.equal(0)
        t.expect(cli({ "serve", "smoke" }, temporary)).to.equal(0)
    end)

    t.it("runs only the selected project's tests", function()
        t.expect(cli({ "--project", temporary, "test" })).to.equal(0)
        t.expect(#fs.entries(fs.join(game, "etc"))).to.equal(2)
    end)

    t.it("generates protocols without a game-side generator", function()
        fs.write(
            fs.join(game, "proto/sample.sproto"),
            [[
.ping { value 0 : integer }
ping 1 { request ping response ping }
]]
        )
        t.expect(cli({ "--project", temporary, "generate", "proto" })).to.equal(0)
        t.expect(fs.mode(fs.join(game, "build/proto/sproto.spb"))).to.equal("file")
    end)

    t.it("generates C# adapters and the identical server SPB", function()
        t.expect(cli({ "--project", temporary, "generate", "client", "csharp" })).to.equal(0)
        t.expect(fs.read(fs.join(game, "build/client/csharp/sproto.spb"))).to
            .equal(fs.read(fs.join(game, "build/proto/sproto.spb")))
        local code = fs.read(fs.join(game, "build/client/csharp/Protocol.g.cs"))
        t.expect(code:find("namespace Skyext.Generated", 1, true) ~= nil).to.equal(true)
    end)

    t.it("generates and checks a project-specific schema", function()
        fs.write(fs.join(game, "schema/sample.sproto"), ".sample { id 0 : integer value 1 : string }\n")
        t.expect(cli({ "--project", temporary, "generate", "schema" })).to.equal(0)
        t.expect(cli({ "--project", temporary, "schema", "accept" })).to.equal(0)
        t.expect(cli({ "--project", temporary, "schema", "check" })).to.equal(0)
        t.expect(fs.mode(fs.join(game, "schema/schema.lock.lua"))).to.equal("file")
    end)

    t.it("packages the project layout, resources and compiled business code", function()
        local embedded = fs.join(temporary, "engine")
        fs.write(fs.join(embedded, "lualib/skyext/sample.lua"), "return true\n")
        fs.write(fs.join(embedded, "lualib/skyext/sample.test.lua"), 'error("excluded")\n')
        fs.write(fs.join(game, "assets/sample.dat"), "asset bytes")
        -- 供部署包按项目相对路径引用嵌入式框架。
        local ctx = project.context(embedded, temporary)
        t.expect(package_command(ctx, "package", { "game" })).to.equal(0)
        local files = archive_files(fs.join(game, "skyext.zip"))
        t.expect(files["engine/lualib/skyext/sample.lua"]:sub(1, 4)).to.equal("\27Lua")
        t.expect(debug.getinfo(assert(load(files["engine/lualib/skyext/sample.lua"]))).source).to
            .equal("@engine/lualib/skyext/sample.lua")
        t.expect(files["game data/lualib/game/sample.lua"]:sub(1, 4)).to.equal("\27Lua")
        t.expect(files["game data/assets/sample.dat"]).to.equal("asset bytes")
        t.expect(files["skyext.project.lua"]).to.equal(fs.read(fs.join(temporary, "skyext.project.lua")))
        t.expect(files["game data/etc/smoke.conf.lua"]).to.equal(fs.read(fs.join(game, "etc/smoke.conf.lua")))
        t.expect(files["game data/lualib/game/sample.test.lua"]).to.be_nil()
        t.expect(files["engine/lualib/skyext/sample.test.lua"]).to.be_nil()
        t.expect(files["example/"]).to.be_nil()
        t.expect(function()
            package_command(project.context(engine, temporary), "package", { "game" })
        end).to
            .throw("framework inside the project")
    end)
end)
