-- Explicit, reflection-free adapters for the SDK's dictionary wire format.
local fs = require "skyext.util.fs"
local M = {}
local scalar = { integer = "long", boolean = "bool", string = "string", binary = "byte[]", double = "double" }
local value_type = { integer = true, boolean = true, double = true }
local function names(tbl)
    local keys = {}
    for key in pairs(tbl) do
        keys[#keys + 1] = key
    end
    table.sort(keys)
    return keys
end
local function identifier(name)
    return "T_" .. name:gsub("%.", "_")
end
local function single(field)
    return scalar[field.typename] and (field.decimal and "double" or scalar[field.typename])
        or identifier(field.typename)
end
local function cs_type(field)
    if field.key then
        assert(not field.map or not field.map_valuefield.array, "C# key/value map array values need a wrapper struct")
        return "Dictionary<"
            .. single(field.map_keyfield)
            .. ", "
            .. (field.map and single(field.map_valuefield) or single(field))
            .. ">"
    elseif field.array then
        return "List<" .. single(field) .. ">"
    end
    return single(field) .. (value_type[field.typename] and "?" or "")
end
local function encode(field, expr)
    return scalar[field.typename] and expr or (expr .. ".ToWire()")
end
local function decode(field, expr)
    return scalar[field.typename] and ("(" .. single(field) .. ")" .. expr)
        or (identifier(field.typename) .. ".FromWire((IDictionary<string, object>)" .. expr .. ")")
end
function M.render(build)
    local out = { "// Generated. Do not edit.", "using System.Collections.Generic;", "namespace Skyext.Generated", "{" }
    local function line(s)
        out[#out + 1] = s
    end
    local used = {}
    for _, name in ipairs(names(build.type)) do
        local cls = identifier(name)
        assert(not used[cls], "C# type name collision: " .. name)
        used[cls] = true
        line("    public sealed class " .. cls)
        line("    {")
        local fields = build.type[name]
        for _, f in ipairs(fields) do
            assert(f.name ~= "ToWire" and f.name ~= "FromWire" and f.name ~= cls, "C# member collision: " .. f.name)
            line("        public " .. cs_type(f) .. " @" .. f.name .. " { get; set; }")
        end
        line("        public Dictionary<string, object> ToWire()")
        line("        {")
        line("            var data = new Dictionary<string, object>();")
        for _, f in ipairs(fields) do
            local prop = "this.@" .. f.name
            line("            if (" .. prop .. " != null)")
            line("            {")
            if f.array then
                local map = f.key ~= nil
                line(
                    "                var items = new "
                        .. (map and "Dictionary<object, object>()" or "List<object>()")
                        .. ";"
                )
                line("                foreach (var item in " .. prop .. ")")
                line("                {")
                if map then
                    line(
                        "                    items.Add(item.Key, "
                            .. encode(f.map and f.map_valuefield or f, "item.Value")
                            .. ");"
                    )
                else
                    line("                    items.Add(" .. encode(f, "item") .. ");")
                end
                line("                }")
                line('                data["' .. f.name .. '"] = items;')
            else
                local expr = value_type[f.typename] and (prop .. ".Value") or prop
                line('                data["' .. f.name .. '"] = ' .. encode(f, expr) .. ";")
            end
            line("            }")
        end
        line("            return data;")
        line("        }")
        line("        public static " .. cls .. " FromWire(IDictionary<string, object> data)")
        line("        {")
        line("            if (data == null) return null;")
        line("            var result = new " .. cls .. "();")
        for _, f in ipairs(fields) do
            line(
                '            if (data.TryGetValue("'
                    .. f.name
                    .. '", out var v_'
                    .. f.name
                    .. ") && v_"
                    .. f.name
                    .. " != null)"
            )
            line("            {")
            local prop = "result.@" .. f.name
            if f.array then
                line("                " .. prop .. " = new " .. cs_type(f) .. "();")
                line(
                    "                foreach (var item in ("
                        .. (f.key and "IDictionary<object, object>" or "IEnumerable<object>")
                        .. ")v_"
                        .. f.name
                        .. ")"
                )
                line("                {")
                if f.key then
                    line(
                        "                    "
                            .. prop
                            .. ".Add("
                            .. decode(f.map_keyfield, "item.Key")
                            .. ", "
                            .. decode(f.map and f.map_valuefield or f, "item.Value")
                            .. ");"
                    )
                else
                    line("                    " .. prop .. ".Add(" .. decode(f, "item") .. ");")
                end
                line("                }")
            else
                line("                " .. prop .. " = " .. decode(f, "v_" .. f.name) .. ";")
            end
            line("            }")
        end
        line("            return result;")
        line("        }")
        line("    }")
    end
    line("    public static class ProtocolNames")
    line("    {")
    used = {}
    for _, name in ipairs(names(build.protocol)) do
        local key = "P_" .. name:gsub("%.", "_")
        assert(not used[key], "C# protocol name collision: " .. name)
        used[key] = true
        line("        public const string " .. key .. ' = "' .. name .. '";')
    end
    line("    }")
    line("}")
    return table.concat(out, "\n") .. "\n"
end
return setmetatable(M, {
    __call = function(_, ctx)
        local parser = fs.join(ctx.engine, "3rd/sprotodump")
        package.path = package.path .. ";" .. fs.join(parser, "?.lua")
        local inputs, namespaces = {}, {}
        for _, root in ipairs({ fs.join(ctx.game, "proto"), fs.join(ctx.engine, "proto") }) do
            for _, file in ipairs(fs.walk(root)) do
                if file.mode == "file" and file.relative:match("%.sproto$") then
                    local ns = file.relative:match("([^/]+)%.sproto$")
                    assert(not namespaces[ns], "duplicate protocol namespace: " .. ns)
                    namespaces[ns] = true
                    inputs[#inputs + 1] = { fs.read(file.path), file.relative, ns }
                end
            end
        end
        local trunk, build = require("core").gen_trunk(inputs)
        local output = fs.join(ctx.game, "build/client/csharp")
        local code = M.render(build)
        fs.mkdir(output)
        require("module.spb")(trunk, build, { outfile = fs.join(output, "sproto.spb") })
        fs.write(fs.join(output, "Protocol.g.cs"), code)
        print("C# client generated: " .. output)
        return 0
    end,
})
