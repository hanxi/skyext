# skyext C# 客户端

核心库面向 .NET Standard 2.1，使用 C# 8；不依赖 Unity、反射生成器或第三方运行时包。支持 Account HTTP、标准 sproto SPB、TCP/WS、登录与会话续接、下行计数、在途请求重发和心跳检测。协议约定见 [客户端接入规范](../../docs/guide/client_protocol.md)。

Unity 工程可通过 Package Manager 的本地路径导入此目录（包名 `com.skyext.client`），或导入 `Runtime/`。核心程序集 `Skyext.Client` 不引用 UnityEngine；`Unity/` 的独立程序集提供 `SessionLifecycle`。Unity 项目使用 .NET Standard 2.1 API 兼容级别。

```csharp
using Skyext.Client;

var account = new AccountClient(new[] { new Uri("https://account.example.com") });
var client = new SkyextClient(account, spbBytes, ct => PlatformTokenAsync(ct));
// 推送可能在登录响应之前到达，先注册回调。
client.Session.Push += (name, data) => HandlePush(name, data);
await client.EnterGameAsync(roleId, serverId);
var response = await client.Session.RequestAsync("role.login_info");
long rid = ((Dictionary<string, object>)response["info"]).Integer("rid");

// 退出游戏时停止后台连接与请求。
await client.Session.CloseAsync();
client.Dispose();
account.Dispose();
```

正式登录由平台提供 token；`AccountClient.DevLoginAsync` 仅用于开发。Account 层还提供选服、查询角色、创角和网关列表。门面每次重连重新发现网关，仅完整登录时请求 token；`preferTcp: false` 选择 WebSocket。

所有 sproto integer、会话 ID、角色 ID 和 JSON 整数使用 `long`，不能经 `float` 或 `double` 转换。binary 使用 `byte[]`；数组解码为 `List<object>`，带 key 的结构体数组解码为 `Dictionary<object, object>`。业务字段使用 `Dictionary<string, object>`，游戏可通过 `generate client csharp` 生成 DTO 与显式映射，不需要修改 SDK；见 [C# 协议生成](../../docs/guide/client_csharp_generation.md)。

`SessionClient` 构造时捕获 `SynchronizationContext`，推送、状态和错误事件通过该上下文派发。Unity 中在主线程创建会话，并在登录前注册推送事件；`await` 后的玩法代码也应保持 Unity 主线程调用规则。可将会话赋给 `SessionLifecycle.Session`，应用回到前台时重新检查连接，组件销毁时停止会话。

`SessionOptions` 可调整连接与握手超时、心跳、重连间隔和在途请求上限（默认 256）。请求取消或连接结束会完成等待，取消只停止客户端等待，不能撤销服务端已执行的业务。完整登录会结束旧在途请求；关键业务应查询状态或用原业务键重试。`SessionClient` 可单独使用，也可替换 `ITransport`、`IProtocolCodec` 与回调派发器。

SDK 每收到 16 个计数内包或 8 KiB 包体会提前发送心跳确认，释放服务器重放缓存；只有一个心跳请求在途，后台角色也会自动推进。空闲仍使用 `PingInterval`（默认 15 秒），响应使用 `HandshakeTimeout`（默认 5 秒）。业务层无需补心跳；计数、续接和容量边界见[协议规范](../../docs/guide/client_protocol.md#loginping102)。

续接握手中连接已断时保留 nonce、接收计数和在途业务，在下一条连接继续续接；只有当前连接仍可用而续接被拒／超时才回退完整登录。转发端点接受后立即关闭也遵守此规则，避免在死连接上通知业务重置状态。

请求等待由响应、取消或超时结束，不依赖底层发送任务何时返回；发送暂时受阻、排队或响应已先到达时也一样。发送仍由连接串行处理，I/O 错误交给会话恢复；取消单个请求不会终止共享连接，也不代表服务端没有执行。回归用受控发送检查点覆盖这四种顺序，真实 TCP 的取消和背压另行验证。

连接清理与监督循环可能并发完成：旧连接取消源已随循环释放时，迟到的断线取消视为已完成，仍继续关闭旧传输及通知。会话测试使用同步 EOF 和握手清理检查点复现该顺序，验证重连后仍可发送业务请求。

排查连接等待时可读取 `client.Session.Diagnostics`，得到监督循环、收发阶段、关闭标志、连接取消状态及在途请求数量；也可检查监督任务是否异常结束。快照不包含业务内容或登录凭据，不触发重连、查询或清理。各阶段可能在读取时继续推进，不能据此判断业务是否已提交或驱动业务重试。常见监督阶段为 `establish`、`online`、`drain-reader`、`drain-heartbeat`、`reconnect-delay` 和 `stopped`。SDK 只更新内存阶段，诊断输出及保存由调用方决定。

`InvalidateNonce()` 使当时进行中的握手失效：已收到但尚未完成处理的旧登录/续接响应不能写回凭据，下一次连接仍完整登录。自动失败重试遵守 `ReconnectDelay`；清理连接本身不会跳过等待。显式 `Reconnect()` 和退出会立即唤醒监督循环。

凭据回调收到连接取消、端点发现收到会话关闭后，SDK 结束自己的等待并忽略迟到结果，不依赖外部任务及时响应取消。迟到异常仍会被观察，结果不能登录已放弃的连接。回调仍负责释放自己的网络或平台资源；取消等待不会撤销已经执行的外部操作。

连接取消后，会话结束对传输读取任务的等待，再排空自己的读取循环并推进重连或关闭；传输的任务即使没有及时完成也不会卡住监督循环。迟到数据不解码、不增加计数、不派发通知，迟到异常仍会被观察。传输仍须在 `Dispose()` 中释放自己的底层资源，SDK 结束等待不代表底层 I/O 已终止。

内置 TCP 传输在 I/O 取消时关闭套接字，避免直接取消 Mono 原生读取留下挂起任务；取消后返回 `OperationCanceledException`。单条业务请求取消仍只结束请求等待，不会因此关闭共享角色连接或撤销服务端业务。

内置传输使用原生 TCP 和 `ClientWebSocket`；WebGL、小程序等平台应实现相应 `ITransport`。核心没有动态代码生成，但 Unity 编辑器、IL2CPP 和目标平台的发布构建仍需在实际项目中验证。

从框架根目录验证（测试程序使用 .NET 10 SDK）：

```bash
./bin/lua sdk/csharp/Tests~/vectors.lua
dotnet run --project sdk/csharp/Tests~/Skyext.Client.Tests.csproj
dotnet run --project sdk/csharp/Tests~/Skyext.Client.Tests.csproj -- --e2e http://127.0.0.1:8080
dotnet run --project sdk/csharp/Tests~/Skyext.Client.Tests.csproj -- --e2e http://127.0.0.1:8080 ws
```

测试使用 Lua sproto 生成的字节夹具交叉验证整数、二进制、Unicode、数组、映射与浮点编码，并验证黑洞连接、重放顺序、重复包和完整重新登录。E2E 需要示例 Account 与 Role 节点及可用的 MongoDB、etcd；默认读取 `example/build/proto/sproto.spb`，可用 `SKYEXT_SPB` 指定其他路径。

在 Linux Unity Editor 的 Mono 上复测同一套 SDK 检查：

```bash
python3 sdk/csharp/Tests~/mono.py --unity /path/to/Editor/Unity --dotnet /path/to/dotnet
```

工具使用编辑器的 Mono 与 netstandard 2.1 引用，编译原始测试及 SDK 源码，不改写测试。它可复现仅在 Mono 出现的 TCP 取消等待；真实回环测试另覆盖拆包、粘包、半包断开、关闭、接收取消，以及背压下发送取消同时结束读取。桌面/Mono 检查不能替代目标平台 Player 验收。

真实 TCP 会话回归还以两个独立会话执行 24 次服务不可用/恢复：拒绝登录、半包响应、同时完整重登、旧请求结束、新请求可用及关闭任务排空。协议编解码使用受控适配；套接字、帧边界和会话监督运行真实实现，不等于目标平台故障已复现或修复。
