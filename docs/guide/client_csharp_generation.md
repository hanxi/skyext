# 生成 C# 客户端协议

从当前游戏工程根目录运行：

```bash
./skyext/bin/skyext generate proto
./skyext/bin/skyext generate client csharp
```

框架示例直接使用 `./bin/skyext`。也可用 `--project <目录>` 选择独立工程。生成器读取游戏 `proto/` 与框架 `proto/`，复用同一解析器，输出：

- `<game>/build/client/csharp/Protocol.g.cs`：DTO、显式 `ToWire` / `FromWire` 与协议名称常量。
- `<game>/build/client/csharp/sproto.spb`：与服务端 `generate proto` 相同的 SPB。

游戏自行同步这两个产物到客户端；不在生成器内保存下游工程路径。

生成代码位于 `Skyext.Generated`，类名为 `T_` 加以 `_` 拼接的完整 sproto 名称，例如 `T_profile_info_response`。字段保留原名并使用 C# `@` 转义。扁平名称或字段与映射方法冲突时生成失败，需要调整协议定义。

| sproto | C# |
| --- | --- |
| integer | `long?`；数组/映射中的值为 `long` |
| integer(n) / double | `double?`；表示明确声明的小数 |
| boolean | `bool?` |
| string / binary | `string` / `byte[]` |
| 结构体 | 生成 DTO |
| 普通数组 | `List<T>` |
| 带主键的结构体数组 | `Dictionary<TKey, TDto>` |
| 两字段 key/value 映射 | `Dictionary<TKey, TValue>` |

两字段 key/value 映射的直接数组值暂不支持，生成器会明确拒绝；可将数组包在结构体中。

`ToWire` 省略 null，`FromWire` 保留缺省字段；空容器与 null 不混淆。integer 映射严格读取 SDK 的 `long`，不会把 `double` 转成整数。数组/映射逐项显式转换，结构体调用对应适配方法，不使用反射、动态代码生成或额外 sproto 运行时。

```csharp
var body = new T_profile_info_request { rid = roleId }.ToWire();
var wire = await client.Session.RequestAsync(ProtocolNames.P_profile_info, body);
var result = T_profile_info_response.FromWire(wire);
```

上述名称取决于游戏协议。可选字段仍由游戏按业务要求检查；生成器不推断“必填”或资产语义。

从框架根目录验证：

```bash
./bin/skyext test scripts/lib/client_csharp.test.lua scripts/lib/project.test.lua
./bin/lua sdk/csharp/Tests~/vectors.lua
dotnet run --project sdk/csharp/Tests~/Skyext.Client.Tests.csproj
```

测试覆盖 Lua/C# 字节契约、整数边界、二进制、Unicode、数组、两类映射、缺省字段，以及独立工程 CLI 生成的一致性。Unity Editor 和目标平台 IL2CPP 构建由接入工程验证。
