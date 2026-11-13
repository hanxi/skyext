local skynet = require "skynet"
local gate = require "config_gate"

local M = {}
local conf = {}

function M.get(key)
    if conf[key] ~= nil then
        return conf[key]
    end

    local value = skynet.getenv(key)
    if value == nil then
        return
    end

    conf[key] = value
    return conf[key]
end

function M.get_boolean(key)
    if conf[key] ~= nil then
        return conf[key]
    end

    local value = skynet.getenv(key)
    if value == nil then
        return
    end

    if value == "true" then
        value = true
    else
        value = false
    end

    conf[key] = value
    return conf[key]
end

function M.get_number(key)
    if conf[key] ~= nil then
        return conf[key]
    end

    local value = skynet.getenv(key)
    if value == nil then
        return
    end

    value = tonumber(value)
    conf[key] = value
    return conf[key]
end

function M.get_table(key)
    local s = M.get(key)
    if type(s) == "string" then
        local f, err1 = load("return " .. s, "@" .. key)
        if not f then
            error("load config failed:" .. err1 .. s)
        end

        local ok, err2 = pcall(f)
        if not ok then
            error("exec config failed:" .. err2)
        end

        s = err2
        conf[key] = s
    end
    return s
end

function M.serialize(t)
    if type(t) == "table" then
        local parts = {}
        for k, v in pairs(t) do
            parts[#parts + 1] = "[" .. M.serialize(k) .. "]=" .. M.serialize(v) .. ","
        end
        -- Different Lua services may enumerate the same table in different orders.
        table.sort(parts)
        return "{" .. table.concat(parts) .. "}"
    elseif type(t) == "string" then
        return string.format("%q", t)
    else
        return tostring(t)
    end
end

local function load_config(config_name)
    local result = {}
    local function getenv(name)
        return assert(os.getenv(name), [[os.getenv() failed: ]] .. name)
    end
    local sep = package.config:sub(1, 1)
    local current_path = [[.]] .. sep
    local function include(filename)
        local last_path = current_path
        local path, name = filename:match([[(.*]] .. sep .. [[)(.*)$]])
        if path then
            if path:sub(1, 1) == sep then -- root
                current_path = path
            else
                current_path = current_path .. path
            end
        else
            name = filename
        end
        local f = assert(io.open(current_path .. name))
        local code = assert(f:read [[*a]])
        code = string.gsub(code, [[%$([%w_%d]+)]], getenv)
        f:close()
        assert(load(code, [[@]] .. filename, [[t]], result))()
        current_path = last_path
    end
    setmetatable(result, { __index = { include = include } })
    include(config_name)
    setmetatable(result, nil)
    return result
end

local function publish(key, value)
    local current = skynet.getenv(key)
    assert(current == nil or current == value, "Conflicting application configuration key: " .. key)
    if current == nil then
        skynet.setenv(key, value)
    end
end

function M.init()
    local app_config_loaded = skynet.getenv("app_config_loaded")
    if app_config_loaded then
        return
    end

    local app_config_path = skynet.getenv("app_config_path")
    if app_config_path == nil then
        error("app_config_path is nil")
    end
    local ok, result = pcall(load_config, app_config_path)
    if not ok then
        error("load app config failed:" .. result)
    end
    assert(result.app_config_loaded == nil, "app_config_loaded is reserved for configuration readiness")
    local values = {}
    for k, v in pairs(result) do
        if type(v) == "table" then
            values[k] = M.serialize(v)
        else
            values[k] = tostring(v)
        end
    end
    -- File I/O and serialization stay outside the process-wide native gate.
    -- No service calls or yields are allowed while publishing. Lua queues are
    -- per service, so they cannot serialize different Skynet worker threads.
    gate.run(function()
        if skynet.getenv("app_config_loaded") then
            return
        end
        -- Check the entire configuration before writing any setting.
        for key, value in pairs(values) do
            local current = skynet.getenv(key)
            assert(current == nil or current == value, "Conflicting application configuration key: " .. key)
        end
        for key, value in pairs(values) do
            publish(key, value)
        end
        -- Readers may bypass the gate only after every setting is available.
        publish("app_config_loaded", "true")
    end)
end

return M
