-- 独立的编码微基准，不包含服务调度、实体队列或网络传输。
local sproto = require "sproto"
local parser = require "sprotoparser"

local recipients = tonumber(arg[1]) or 1000
local broadcasts = tonumber(arg[2]) or 1000
assert(math.type(recipients) == "integer" and recipients > 0, "recipients must be a positive integer")
assert(math.type(broadcasts) == "integer" and broadcasts > 0, "broadcasts must be a positive integer")

local schema = sproto.new(parser.parse([[
.package { type 0 : integer session 1 : integer }
notify 1 {
    request { channel 0 : string text 1 : string }
}
]]))
local encode = schema:host("package"):attach(schema)
local message = { channel = "world", text = string.rep("x", 256) }
local expected = encode("notify", message)
for _, shared in ipairs({ false, true }) do
    collectgarbage("collect")
    local started, bytes = os.clock(), 0
    for _ = 1, broadcasts do
        local packet = shared and encode("notify", message)
        for _ = 1, recipients do
            local encoded = packet or encode("notify", message)
            assert(encoded == expected)
            bytes = bytes + #encoded
        end
    end
    print(
        string.format(
            "%s recipients=%d broadcasts=%d encodes=%d CPU=%.6fs bytes=%d",
            shared and "shared" or "per_recipient",
            recipients,
            broadcasts,
            shared and broadcasts or recipients * broadcasts,
            os.clock() - started,
            bytes
        )
    )
end
