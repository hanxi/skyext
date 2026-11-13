local skynet = require "skynet"
local mode = ...

skynet.start(function()
    if mode == "worker" then
        local config = require "skyext.config"
        local getenv = skynet.getenv
        skynet.getenv = function(key)
            local value = getenv(key)
            if key == "fixture_value" and value == nil then
                -- Widen a legitimate read/write scheduling window. Keep the
                -- real getter value and native SETENV setter, without yielding.
                local deadline = os.clock() + 0.05
                while os.clock() < deadline do
                end
            end
            return value
        end
        skynet.dispatch("lua", function()
            config.init()
            assert(config.get("fixture_value") == "shared")
            local values = assert(config.get_table("fixture_table"))
            assert(values.count == 9007199254740993 and values.names[2] == "b")
            assert(getenv("app_config_loaded") == "true")
            skynet.retpack(true)
        end)
    else
        local workers = {}
        for i = 1, 16 do
            workers[i] = skynet.newservice("node", "worker")
        end
        local done = 0
        for _, worker in ipairs(workers) do
            skynet.fork(function()
                assert(skynet.call(worker, "lua", "init"))
                done = done + 1
            end)
        end
        while done < #workers do
            skynet.sleep(1)
        end
        print("PASS simultaneous configuration publication: " .. #workers .. " services")
        os.exit(0)
    end
end)
