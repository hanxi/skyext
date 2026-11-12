local lfs = require "lfs"
local zip = require "scripts.lib.zip"

local function publish(fs, path, entries, writer)
    fs.mkdir(path:match("^(.*)[/\\][^/\\]+$") or ".")
    local temp = path .. ".tmp-" .. tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999)) .. ".zip"
    assert(not fs.mode(temp), "temporary archive already exists: " .. temp)
    local write_archive = writer or zip.write
    write_archive(temp, entries)
    if fs.mode(path) then
        assert(fs.mode(path) == "file", "archive target is not a file: " .. path)
        assert(os.remove(path))
    end
    assert(os.rename(temp, path))
    print(string.format("打包完成: %s (%d 项)", path, #entries))
end

local function sorted_manifest(manifest)
    local entries = {}
    for _, item in pairs(manifest) do
        entries[#entries + 1] = item
    end
    table.sort(entries, function(a, b)
        return a.relative < b.relative
    end)
    return entries
end

local function package_framework(ctx, args)
    local platform = assert(args[2], "用法: package framework <platform>")
    assert(platform:match("^[%w][%w_-]*$") and not args[3], "invalid framework platform")
    local fs = ctx.fs
    local entries = fs.walk(ctx.engine, function(relative)
        local name = relative:match("[^/]+$")
        if
            name:match("^%.git")
            or name == ".claude"
            or name == ".aone_copilot"
            or name == ".vscode"
            or name == ".DS_Store"
            or name == "node_modules" -- sdk/ts 的依赖树：体积大、.bin 里有跨目录符号链接
            or name:match("^%._")
            or name:match("^%.env")
            or name:match("^%.skytest_.*%.conf%.lua$")
        then
            return false
        end
        if name == "build-output" or name == "release-assets" or name == "coverage" or name == "logs" then
            return false
        end
        if relative == "example/dist" or relative == "example/skyext.zip" or relative == "3rd/sprotodump" then
            return false
        end
        if
            relative:match("^sdk/csharp/.*[/]bin$")
            or relative:match("^sdk/csharp/.*[/]obj$")
            or relative == "sdk/csharp/bin"
            or relative == "sdk/csharp/obj"
            or relative == "sdk/csharp/Build~"
        then
            return false
        end
        return true
    end)
    local output = fs.join(ctx.engine, "release-assets", "skyext-" .. platform .. ".zip")
    publish(fs, output, entries, function(temp)
        local stage = fs.temporary_dir(fs.join(ctx.engine, "release-assets"))
        local prepared, err = xpcall(function()
            for _, item in ipairs(entries) do
                local dest = fs.join(stage, item.relative)
                if item.mode == "directory" then
                    fs.mkdir(dest)
                else
                    fs.mkdir(dest:match("^(.*)[/\\][^/\\]+$") or stage)
                    local linked = lfs.link(item.path, dest)
                    if not linked then
                        fs.copy(item.path, dest)
                    end
                end
            end
        end, debug.traceback)
        if not prepared then
            fs.remove_tree(stage)
            error(err, 0)
        end
        local ok, code = pcall(ctx.process.run, { "zip", "-qr", temp, "." }, { cwd = stage })
        fs.remove_tree(stage)
        if ok and code == 0 then
            return
        end
        if not ok or code == 127 then
            io.stderr:write("zip 不可用，回退为无压缩 ZIP\n")
            os.remove(temp)
            zip.write(temp, entries)
            return
        end
        os.remove(temp)
        error("zip failed with exit code " .. tostring(code))
    end)
end

local function package_game(ctx, args)
    assert(#args == 1, "用法: package game")
    local fs = ctx.fs
    local project = require "scripts.lib.project"
    local engine_prefix =
        assert(project.relative(ctx.root, ctx.engine), "package game requires the framework inside the project")
    local game_prefix = assert(project.relative(ctx.root, ctx.game), "game directory must be inside the project")
    local temp = fs.temporary_dir()
    local manifest = {}
    local next_file = 0
    local function prefixed(prefix, relative)
        return prefix == "" and relative or prefix .. "/" .. relative
    end
    local function add(relative, source, mode)
        manifest[relative] = { relative = relative, path = source, mode = mode }
    end
    local function compiled(relative, source)
        local input = fs.read(source)
        if input:sub(1, 4) == "\27Lua" then
            add(relative, source, "file")
            return
        end
        next_file = next_file + 1
        local dest = fs.join(temp, tostring(next_file) .. ".luac")
        fs.write(dest, string.dump(assert(load(input, "@" .. relative, "t"))))
        add(relative, dest, "file")
    end
    local function accept(relative)
        local name = relative:match("[^/]+$")
        return not name:match("^%.")
            and not name:match("%.test$")
            and not name:match("%.test%.lua$")
            and name ~= "node_modules"
            and name ~= "coverage"
            and name ~= "logs"
            and name ~= "dist"
            and name ~= "release-assets"
            and name ~= "build-output"
            and name ~= "skyext.zip"
            and not name:match("^skyext%.zip%.tmp%-")
    end
    local function tree(source, prefix, filter, keep_source)
        if fs.mode(source) ~= "directory" then
            return
        end
        if prefix ~= "" then
            add(prefix, source, "directory")
        end
        for _, item in
            ipairs(fs.walk(source, function(relative)
                return accept(relative) and (not filter or filter(relative))
            end))
        do
            local relative = prefixed(prefix, item.relative)
            if
                item.mode == "file"
                and relative:match("%.lua$")
                and not (keep_source and keep_source(item.relative))
            then
                compiled(relative, item.path)
            else
                add(relative, item.path, item.mode)
            end
        end
    end
    local ok, err = xpcall(function()
        -- 只收运行时目录，避免把项目其他仓库和依赖源码打进部署包。
        for _, directory in ipairs({
            "lualib",
            "service",
            "scripts",
            "schema",
            "proto",
            "sdk/lua",
            "public",
            "bin",
            "skynet/lualib",
            "skynet/service",
        }) do
            tree(fs.join(ctx.engine, directory), prefixed(engine_prefix, directory), nil, function()
                return directory == "bin"
            end)
        end
        for _, directory in ipairs({ "luaclib", "cservice", "skynet/luaclib", "skynet/cservice" }) do
            tree(fs.join(ctx.engine, directory), prefixed(engine_prefix, directory), function(relative)
                return fs.mode(fs.join(ctx.engine, directory, relative)) == "directory"
                    or relative:match("%.so$") ~= nil
            end)
        end
        local excluded = {
            "tools/gamepass",
            "tools/phaser-game",
            "tools/browser_e2e.mjs",
            "tools/mongodb/db",
            "tools/etcd/etcd1_data",
            "tools/etcd/etcd2_data",
            "tools/etcd/etcd3_data",
        }
        local function game_filter(relative)
            if project.relative(ctx.game, ctx.engine) == relative or relative == "3rd" then
                return false
            end
            for _, path in ipairs(excluded) do
                if relative == path then
                    return false
                end
            end
            return true
        end
        -- 配置、协议、schema 和生成物保留原文；业务 Lua 编译，其余资源原样保留。
        local source_directories = { etc = true, tools = true, proto = true, schema = true, build = true }
        tree(ctx.game, game_prefix, game_filter, function(relative)
            return source_directories[relative:match("^[^/]+")]
        end)
        for _, base in ipairs({ { ctx.root, "" }, { ctx.engine, engine_prefix } }) do
            for _, name in ipairs({ "README.md", "LICENSE" }) do
                local source = fs.join(base[1], name)
                if fs.mode(source) == "file" then
                    add(prefixed(base[2], name), source, "file")
                end
            end
        end
        if ctx.project_file then
            local relative = assert(project.relative(ctx.root, fs.absolute(ctx.project_file)))
            add(relative, ctx.project_file, "file")
        end
        local logs = fs.join(ctx.root, "logs")
        if fs.mode(logs) == "directory" then
            add("logs", logs, "directory")
        end
        publish(fs, fs.join(ctx.game, "skyext.zip"), sorted_manifest(manifest))
    end, debug.traceback)
    fs.remove_tree(temp)
    if not ok then
        error(err, 0)
    end
end

return function(ctx, _, args)
    local target = args[1]
    if not target or target == "-h" or target == "--help" then
        print([[用法:
  ./bin/skyext package game                 打包当前游戏部署包 <game>/skyext.zip
  ./bin/skyext package framework <platform> 打包平台框架发布包 release-assets/skyext-<platform>.zip]])
        return 0
    end
    if (target == "game" or target == "framework") and (args[2] == "-h" or args[2] == "--help") and not args[3] then
        print(
            target == "game" and "用法: ./bin/skyext package game"
                or "用法: ./bin/skyext package framework <platform>"
        )
        return 0
    end
    if target == "game" then
        package_game(ctx, args)
    elseif target == "framework" then
        package_framework(ctx, args)
    else
        error("unknown package target: " .. target)
    end
    return 0
end
