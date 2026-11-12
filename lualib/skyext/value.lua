-- 确定性的持久化值格式 v1。支持整数、浮点、文本/字节串、布尔和普通 table。
-- 十六进制避免 BSON 对特殊前缀字符串的类型解释；不执行持久化内容。
local M = {}
local function encode(value, seen, depth)
    assert(depth <= 32, "value nesting exceeds 32")
    local kind = type(value)
    if kind == "nil" then
        return "n"
    elseif kind == "boolean" then
        return value and "t" or "f"
    elseif kind == "number" then
        return math.type(value) == "integer" and ("i" .. string.pack("<i8", value)) or ("d" .. string.pack("<d", value))
    elseif kind == "string" then
        return "s" .. string.pack("<I4", #value) .. value
    end
    assert(kind == "table" and not seen[value], "unsupported or cyclic value")
    seen[value] = true
    local entries = {}
    for key, item in pairs(value) do
        assert(type(key) == "string" or math.type(key) == "integer", "unsupported table key")
        entries[#entries + 1] = { encode(key, seen, depth + 1), encode(item, seen, depth + 1) }
    end
    table.sort(entries, function(a, b)
        return a[1] < b[1]
    end)
    local result = { "m", string.pack("<I4", #entries) }
    for _, entry in ipairs(entries) do
        result[#result + 1] = entry[1] .. entry[2]
    end
    seen[value] = nil
    return table.concat(result)
end

function M.encode(value)
    local bytes = "v1" .. encode(value, {}, 0)
    assert(#bytes <= 65536, "encoded value exceeds 64 KiB")
    return (bytes:gsub(".", function(c)
        return string.format("%02x", c:byte())
    end))
end

function M.decode(hex)
    assert(type(hex) == "string" and #hex <= 131072 and #hex % 2 == 0 and not hex:find("[^%da-f]"), "invalid value")
    local bytes = hex:gsub("..", function(c)
        return string.char(tonumber(c, 16))
    end)
    assert(bytes:sub(1, 2) == "v1", "unknown value format")
    local position = 3
    local function unpack_value(depth)
        assert(depth <= 32, "value nesting exceeds 32")
        local tag = bytes:sub(position, position)
        position = position + 1
        if tag == "n" then
            return nil
        elseif tag == "t" then
            return true
        elseif tag == "f" then
            return false
        elseif tag == "i" or tag == "d" then
            local value
            value, position = string.unpack(tag == "i" and "<i8" or "<d", bytes, position)
            return value
        elseif tag == "s" then
            local length
            length, position = string.unpack("<I4", bytes, position)
            assert(length <= #bytes - position + 1, "truncated value")
            local value = bytes:sub(position, position + length - 1)
            position = position + length
            return value
        end
        assert(tag == "m", "invalid value tag")
        local count
        count, position = string.unpack("<I4", bytes, position)
        assert(count <= #bytes - position + 1, "invalid table length")
        local result = {}
        for _ = 1, count do
            local key = unpack_value(depth + 1)
            assert(type(key) == "string" or math.type(key) == "integer", "invalid table key")
            result[key] = unpack_value(depth + 1)
        end
        return result
    end
    local result = unpack_value(0)
    assert(position == #bytes + 1, "trailing value bytes")
    return result
end

return M
