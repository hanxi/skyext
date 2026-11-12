local t = require "skytest"
local fs = require "skyext.util.fs"
local lfs = require "lfs"
local registry = require "skyext.channel_registry"
local source = fs.join(os.getenv("SKYTEST_ENGINE_ROOT") or lfs.currentdir(), "service/channel.lua")

local function harness()
    local h = { sent = {}, encodes = 0 }
    local noop = function() end
    local modules = {
        skynet = {
            start = function(fn)
                fn()
            end,
            register = noop,
            self = function()
                return 1
            end,
            send = function(agent, _, cmd, members, key, packet)
                h.sent[#h.sent + 1] = { agent = agent, cmd = cmd, members = members, key = key, packet = packet }
            end,
        },
        ["skynet.cluster"] = { register = noop },
        ["skyext.channel_registry"] = registry,
        ["skyext.entity.types"] = {
            calc_agent_index = function(_, id)
                return id % 16 + 1
            end,
            format_agent_service_name = function(name, index)
                return name .. ":" .. index
            end,
        },
        ["skyext.cmd_api"] = {
            dispatch = function(cmd)
                h.cmd = cmd
            end,
        },
        ["skyext.cluster_discovery"] = { register = noop },
        ["skyext.sproto_api"] = {
            encode_notify = function(name, args)
                h.encodes = h.encodes + 1
                return name .. ":" .. args.text
            end,
        },
    }
    assert(loadfile(
        source,
        "t",
        setmetatable({
            require = function(name)
                return assert(modules[name], name)
            end,
        }, { __index = _G })
    ))()
    return h
end

t.describe("channel fanout", function()
    t.it("encodes once and batches by agent while preserving every member and fencing token", function()
        local h = harness()
        for id = 1, 1000 do
            h.cmd.subscribe("world", "member", id, id + 1000)
        end
        h.cmd.publish("world", "chat.message", { text = "hello" })
        t.expect(h.encodes).to.equal(1)
        t.expect(#h.sent).to.equal(16)
        local received = {}
        for _, batch in ipairs(h.sent) do
            t.expect(batch.cmd).to.equal("channel_push")
            t.expect(batch.key).to.equal("world")
            t.expect(batch.packet).to.equal("chat.message:hello")
            for _, member in ipairs(batch.members) do
                t.expect(received[member.id]).to.be_nil()
                t.expect(member.token).to.equal(member.id + 1000)
                received[member.id] = true
            end
        end
        for id = 1, 1000 do
            t.expect(received[id]).to.equal(true)
        end
        h.cmd.publish("world", "chat.message", { text = "next" })
        t.expect(h.encodes).to.equal(2)
        t.expect(h.sent[17].packet).to.equal("chat.message:next")
    end)

    t.it("does not encode a broadcast with no local subscribers", function()
        local h = harness()
        h.cmd.publish("empty", "chat.message", { text = "hello" })
        t.expect(h.encodes).to.equal(0)
        t.expect(h.sent).to.equal({})
    end)
end)
