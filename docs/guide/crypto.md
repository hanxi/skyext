# 加密辅助

`require "crypto"` 使用框架已链接的 OpenSSL。所有消息、摘要和密钥均为 Lua 字符串，可包含零字节。

| 函数 | 返回值 |
| --- | --- |
| `sha256(message)` | 32 字节原始 SHA-256 摘要 |
| `hmac_sha256(key, message)` / `hmac_sha512(key, message)` | 原始 HMAC 摘要 |
| `base64urlencode(bytes)` / `base64urldecode(text)` | 无填充 Base64URL 文本 / 原始字节 |
| `random_bytes(count)` | 密码学随机字节 |
| `const_equals(a, b)` | 等长时恒定时间比较；长度不同时返回 `false` |

`sha256` 适用于产物完整性校验，不提供来源认证。需要鉴权时使用签名或 HMAC。十六进制格式由调用方转换，例如：

```lua
local crypto = require "crypto"
local digest = crypto.sha256("abc")
local hex = digest:gsub(".", function(byte)
    return string.format("%02x", byte:byte())
end)
```

通用向量测试：`./bin/skyext test lualib/skyext/crypto.test.lua`。
