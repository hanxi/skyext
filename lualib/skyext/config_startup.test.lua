local t = require "skytest"
local fs = require "skyext.util.fs"
local process = require "tool_process"
local lfs = require "lfs"

t.describe("application configuration with real worker threads", function()
    t.it("publishes a complete immutable configuration once across simultaneous services", function()
        local root = fs.absolute(os.getenv("SKYTEST_ENGINE_ROOT") or os.getenv("SKYTEST_ROOT") or lfs.currentdir())
        local dir = fs.temporary_dir()
        local ok, err = pcall(function()
            local app = fs.join(dir, "app.lua")
            fs.write(
                app,
                'fixture_value = "shared"\nfixture_table = { count = 9007199254740993, names = { "a", "b" } }\n'
            )
            for _, threads in ipairs({ 2, 4, 8 }) do
                local conf = fs.join(dir, "node.conf.lua")
                local lines = {
                    string.format("thread = %d", threads),
                    "harbor = 0",
                    'bootstrap = "snlua bootstrap"',
                    -- The stock loader defers framework initialization until
                    -- the worker barrier. The C logger needs no app settings.
                    string.format("lualoader = %q", fs.join(root, "skynet/lualib/loader.lua")),
                    string.format(
                        "luaservice = %q",
                        t.data_path("?.lua") .. ";" .. fs.join(root, "skynet/service/?.lua")
                    ),
                    string.format(
                        "lua_path = %q",
                        fs.join(root, "lualib/?.lua")
                            .. ";"
                            .. fs.join(root, "lualib/?/init.lua")
                            .. ";"
                            .. fs.join(root, "skynet/lualib/?.lua")
                    ),
                    string.format(
                        "lua_cpath = %q",
                        fs.join(root, "luaclib/?.so") .. ";" .. fs.join(root, "skynet/luaclib/?.so")
                    ),
                    string.format("cpath = %q", fs.join(root, "skynet/cservice/?.so")),
                    string.format("app_config_path = %q", app),
                    'start = "node"',
                }
                fs.write(conf, table.concat(lines, "\n") .. "\n")
                local binary = package.config:sub(1, 1) == "\\" and "skynet.exe" or "skynet"
                local code, timed_out = process.run(
                    { fs.join(root, "bin", binary), conf },
                    { cwd = root, timeout = 15 }
                )
                t.expect(timed_out).to.equal(false)
                t.expect(code).to.equal(0)
            end
        end)
        fs.remove_tree(dir)
        if not ok then
            error(err, 0)
        end
    end)
end)
