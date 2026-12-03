using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Skyext.Client;
using Skyext.Generated;

internal static partial class Program
{
    private static void Check(bool ok, string message)
    {
        if (!ok)
        {
            throw new Exception(message);
        }
    }
    private static byte[] Hex(string name)
    {
        string text = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "Fixtures", name)).Trim();
        return Enumerable.Range(0, text.Length / 2).Select(i => Convert.ToByte(text.Substring(i * 2, 2), 16)).ToArray();
    }
    private static async Task Until(Func<bool> predicate)
    {
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        while (!predicate())
        {
            await Task.Delay(5, timeout.Token);
        }
    }
    private static async Task Test(string name, Func<Task> test)
    {
        await TestTasks.WaitAsync(test(), TimeSpan.FromSeconds(10));
        Console.WriteLine("PASS " + name);
    }

    public static async Task<int> Main(string[] args)
    {
        try
        {
            if (args.Length > 0 && args[0] == "--e2e")
            {
                await E2e(args[1], args.Length > 2 && args[2] == "ws");
                return 0;
            }
            await AcknowledgementTests();
            await Test("Generated DTO adapters preserve Lua values and field absence", () =>
            {
                var codec = new SprotoCodec(Hex("schema.hex"), "package");
                var request = codec.Decode(Hex("request.hex"));
                var dto = T_payload.FromWire(request.Body);
                Check(dto.id == long.MaxValue && dto.integers[0] == long.MinValue, "DTO int64");
                Check(dto.raw.SequenceEqual(new byte[] { 0, 128, 255 }), "DTO binary");
                Check(dto.children[7].name == "seven" && dto.nested.id == -2147483649L, "DTO nested/indexed map");
                Check(dto.values["alpha"] == long.MaxValue, "DTO key/value map");
                Check(dto.@fixed == -12.34 && dto.flags.SequenceEqual(new[] { true, false, true }), "DTO decimal/bool array");
                Check(codec.EncodeRequest("echo", dto.ToWire(), 9007199254740993L).SequenceEqual(Hex("request.hex")), "DTO to Lua bytes");
                var absent = T_payload.FromWire(new Dictionary<string, object>());
                Check(!absent.id.HasValue && absent.ToWire().Count == 0, "DTO optional field absence");
                bool strict = false;
                try
                {
                    T_payload.FromWire(new Dictionary<string, object> { ["id"] = 1.5 });
                }
                catch (InvalidCastException) { strict = true; }
                Check(strict, "DTO rejects floating point integer conversion");
                return Task.CompletedTask;
            });
            await Test("Lua wire vectors: int64, binary, Unicode, arrays, maps, fixed decimals", () =>
            {
                var codec = new SprotoCodec(Hex("schema.hex"), "package");
                var payload = new Dictionary<string, object>
                {
                    ["id"] = long.MaxValue,
                    ["text"] = "你好 🌍",
                    ["raw"] = new byte[] { 0, 128, 255 },
                    ["enabled"] = true,
                    ["integers"] = new object[] { long.MinValue, -1L, 0L, long.MaxValue },
                    ["names"] = new[] { "", "hello", "测试" },
                    ["nested"] = new Dictionary<string, object> { ["id"] = -2147483649L, ["name"] = "nested" },
                    ["children"] = new Dictionary<object, object> { [7L] = new Dictionary<string, object> { ["id"] = 7L, ["name"] = "seven" } },
                    ["doubles"] = new[] { -1.25, 0.0, 1.5 },
                    ["flags"] = new[] { true, false, true },
                    ["fixed"] = -12.34,
                    ["values"] = new Dictionary<object, object> { ["alpha"] = long.MaxValue },
                };
                var encoded = codec.EncodeRequest("echo", payload, 9007199254740993L);
                Check(encoded.SequenceEqual(Hex("request.hex")), "request must match Lua bytes: " + BitConverter.ToString(SprotoCodec.Unpack(encoded)) + " expected " + BitConverter.ToString(SprotoCodec.Unpack(Hex("request.hex"))));
                var response = codec.Decode(Hex("response.hex"));
                Check(response.Session == 9007199254740993L && response.Body.Integer("id") == long.MaxValue, "int64 precision");
                Check(response.Body.Bytes("raw").SequenceEqual(new byte[] { 0, 128, 255 }), "binary transparency");
                Check((string)response.Body["text"] == "你好 🌍", "UTF-8");
                Check(((List<object>)response.Body["integers"]).Cast<long>().SequenceEqual(new[] { long.MinValue, -1L, 0L, long.MaxValue }), "signed integer array");
                Check((double)response.Body["fixed"] == -12.34, "fixed decimal");
                Check(codec.Decode(Hex("response.hex")).Body == null, "duplicate response header remains readable");
                Check(codec.Decode(Hex("push.hex")).Name == "notice", "server notification");
                return Task.CompletedTask;
            });
            await Test("packing: runs, padding and malformed packets", () =>
            {
                var bytes = Enumerable.Range(0, 5000).Select(i => (byte)(i % 251)).ToArray();
                var unpacked = SprotoCodec.Unpack(SprotoCodec.Pack(bytes));
                Check(unpacked.Take(bytes.Length).SequenceEqual(bytes), "packing round trip");
                try
                {
                    SprotoCodec.Unpack(new byte[] { 255, 1, 0 });
                    throw new Exception("accepted truncation");
                }
                catch (InvalidDataException) { }
                return Task.CompletedTask;
            });
            await Test("JSON keeps int64 and rejects malformed values", () =>
            {
                var data = (Dictionary<string, object>)Json.Parse("{\"rid\":9223372036854775807,\"text\":\"你好\\u0000\",\"ok\":true}");
                Check(data.Integer("rid") == long.MaxValue, "JSON precision");
                Check(((Dictionary<string, object>)Json.Parse(Json.Stringify(data))).Text("text") == "你好\0", "JSON round trip");
                foreach (var invalid in new[] { "01", "1.", "[true,]", "{\"x\":1,}", "9223372036854775808" })
                {
                    try
                    {
                        Json.Parse(invalid);
                        throw new Exception("accepted malformed JSON: " + invalid);
                    }
                    catch (InvalidDataException) { }
                }

                return Task.CompletedTask;
            });
            await Test("resumption resends the original request id", async () =>
            {
                var server = new Server { HoldBusiness = true };
                using var client = server.Client();
                Check(await client.StartAsync(), "login");
                var request = client.RequestAsync("echo");
                await Until(() => server.Business.Count == 1);
                server.HoldBusiness = false;
                client.Reconnect();
                Check((await request).Integer("ok") == 1, "pending request survived");
                Check(server.Business.Count >= 2 && server.Business.First() == server.Business.Last(), "original id reused");
                Check(server.Logins == 1 && server.Resumes == 1, "resume must not refresh token");
                await client.CloseAsync();
            });
            await Test("duplicate responses and undecodable packets count", async () =>
            {
                var server = new Server();
                using var client = server.Client();
                await client.StartAsync();
                await client.RequestAsync("echo");
                long id = server.Business.Last();
                server.Current.Reply(id, new Dictionary<string, object> { ["ok"] = 1L });
                server.Current.Raw(new byte[] { 255 });
                await Until(() => client.Received == 3);
                await client.CloseAsync();
            });
            await Test("push before login response remains counted", async () =>
            {
                var server = new Server { PushBeforeLogin = true };
                using var client = server.Client();
                Check(await client.StartAsync(), "login");
                Check(client.Received == 1, "early push counter");
                await client.CloseAsync();
            });
            foreach (bool replayFirst in new[] { true, false })
            {
                await Test("replay order relative to resume response: " + replayFirst, async () =>
                {
                    var server = new Server { Replay = true, ReplayFirst = replayFirst };
                    using var client = server.Client();
                    await client.StartAsync();
                    client.Reconnect();
                    await Until(() => server.Resumes == 1 && client.Online);
                    Check(client.Received == 1, "replay counted once");
                    await client.CloseAsync();
                });
            }

            await Test("failed resume fails pending requests and performs full login", async () =>
            {
                var server = new Server { HoldBusiness = true, RejectResume = true };
                using var client = server.Client();
                await client.StartAsync();
                var pending = client.RequestAsync("echo");
                await Until(() => server.Business.Count == 1);
                client.Reconnect();
                Check(await pending == null, "pending fails after full login");
                await Until(() => server.Logins == 2 && client.Online);
                await client.CloseAsync();
            });
            await Test("heartbeat detects a blackholed connection", async () =>
            {
                var server = new Server { IgnorePing = true };
                using var client = server.Client(fastHeartbeat: true);
                await client.StartAsync();
                await Until(() => server.Resumes >= 1);
                await client.CloseAsync();
            });
            await Test("counter mismatch invalidates nonce", async () =>
            {
                var server = new Server { BadPingCount = true };
                using var client = server.Client(fastHeartbeat: true);
                await client.StartAsync();
                await Until(() => server.Logins >= 2);
                Check(server.Resumes == 0, "mismatch must force full login");
                await client.CloseAsync();
            });
            await Test("pending capacity and cancellation are bounded", async () =>
            {
                var server = new Server { HoldBusiness = true };
                using var client = server.Client(limit: 1);
                await client.StartAsync();
                using var cancellation = new CancellationTokenSource();
                var first = client.RequestAsync("echo", cancellation: cancellation.Token);
                await Until(() => server.Business.Count == 1);
                try
                {
                    await client.RequestAsync("echo");
                    throw new Exception("accepted capacity overflow");
                }
                catch (InvalidOperationException) { }
                cancellation.Cancel();
                Check(await first == null, "cancelled pending completes");
                await client.CloseAsync();
            });
            await Test("reconnect tolerates a connection cycle drained during pending cleanup", async () =>
            {
                var server = new Server { IgnorePing = true };
                using var client = server.Client();
                Check(await client.StartAsync(), "login");
                var pending = client.RequestAsync("login.ping");
                await Until(() => server.Codec.Requests.Values.Any(r => r.Name == "login.ping"));
                var previous = server.Current;
                using var reconnecting = new ManualResetEventSlim();
                server.Connecting = () => reconnecting.Set();
                server.Codec.Forgetting = () =>
                {
                    server.Codec.Forgetting = null;
                    // Inline EOF enters the reader's finally on this thread.
                    // Hold cleanup until the supervisor has disposed that cycle
                    // and started connecting again, before Drop calls Cancel.
                    previous.Dispose();
                    Check(reconnecting.Wait(TimeSpan.FromSeconds(3)), "supervisor drains the old cycle");
                };
                client.Reconnect();
                Check(await pending == null, "old handshake completes");
                await Until(() => server.Resumes == 1 && client.Online);
                Check((await client.RequestAsync("echo")).Integer("ok") == 1, "new connection remains usable");
                await client.CloseAsync();
            });
            await Test("TCP transport framing, EOF, cancellation and disposal", TransportCases.RunAsync);
            await Test("automatic failed-login retries wait while explicit reconnect wakes the delay", async () =>
            {
                var server = new Server { RejectLogin = true };
                using var client = server.Client(reconnectDelay: TimeSpan.FromSeconds(30));
                Check(!await client.StartAsync(), "rejected login");
                await Task.Delay(150);
                Check(server.Logins == 1, "automatic retries must honor ReconnectDelay");
                server.RejectLogin = false;
                client.Reconnect();
                await Until(() => client.Online);
                Check(server.Logins == 2, "explicit reconnect interrupts the delay");
                await TestTasks.WaitAsync(client.CloseAsync(), TimeSpan.FromSeconds(3));
            });
            await Test("invalidating a nonce cannot be undone by a late resume response", async () =>
            {
                var server = new Server();
                using var client = server.Client();
                Check(await client.StartAsync(), "login");
                server.Codec.Decoding = packet =>
                {
                    if (server.Codec.Requests[packet.Session].Name == "login.resume")
                    {
                        server.Codec.Decoding = null;
                        client.InvalidateNonce();
                    }
                };
                client.Reconnect();
                await Until(() => client.Online);
                Check(server.Logins == 2 && server.Resumes == 1,
                    "late resume must not restore an explicitly invalidated nonce");
                await client.CloseAsync();
            });
            await Test("TCP backpressure cancellation drains send and receive", TransportCases.RunBackpressuredSendAsync);
            await Test("invalidating a nonce rejects a late initial login response", async () =>
            {
                var server = new Server();
                using var client = server.Client();
                server.Codec.Decoding = packet =>
                {
                    server.Codec.Decoding = null;
                    client.InvalidateNonce();
                };
                var starting = client.StartAsync();
                await Until(() => client.Online);
                Check(!await starting && server.Logins == 2 && server.Resumes == 0,
                    "invalidated initial login cannot turn the next attempt into a resume");
                await client.CloseAsync();
            });
            await Test("request cancellation ends waiting during an active send", CancelActiveSend);
            await Test("request cancellation ends waiting behind the send gate", CancelQueuedSend);
            await Test("a decoded response does not wait for the send continuation", ReplyBeforeSendContinuation);
            await Test("handshake timeout ends waiting during an active send", TimeoutActiveSend);
            await Test("real TCP concurrent sessions recover through rejected logins and partial replies", SocketSessionRecovery);
            await Test("reconnect abandons a credential task that ignores connection cancellation", async () =>
            {
                var server = new Server();
                var stalled = new TaskCompletionSource<Dictionary<string, object>>(TaskCreationOptions.RunContinuationsAsynchronously);
                int calls = 0;
                var options = CallbackOptions(server);
                options.LoginParameters = _ => Interlocked.Increment(ref calls) == 1 ? stalled.Task : Task.FromResult(new Dictionary<string, object> { ["rid"] = 1L });
                using var client = new SessionClient(options);
                var starting = client.StartAsync();
                await Until(() => Volatile.Read(ref calls) == 1);
                client.Reconnect();
                await Until(() => client.Online);
                Check(await starting && calls == 2 && server.Logins == 1, "fresh connection logs in without the cancelled credential task");
                stalled.TrySetResult(new Dictionary<string, object> { ["rid"] = 99L });
                await Task.Delay(30);
                Check(client.Online && server.Logins == 1, "late credentials cannot log in on the abandoned connection");
                await TestTasks.WaitAsync(client.CloseAsync(), TimeSpan.FromSeconds(1));
            });
            await Test("close ends a cancelled credential wait even if its task never completes", async () =>
            {
                var server = new Server();
                var stalled = new TaskCompletionSource<Dictionary<string, object>>(TaskCreationOptions.RunContinuationsAsynchronously);
                int calls = 0;
                var options = CallbackOptions(server);
                options.LoginParameters = _ => { Interlocked.Increment(ref calls); return stalled.Task; };
                using var client = new SessionClient(options);
                var starting = client.StartAsync();
                await Until(() => Volatile.Read(ref calls) == 1);
                await TestTasks.WaitAsync(client.CloseAsync(), TimeSpan.FromSeconds(1));
                Check(!await starting && client.Diagnostics.Supervisor == "stopped", "closed supervisor does not wait on external credentials");
                stalled.TrySetException(new InvalidOperationException("late provider failure"));
            });
            await Test("close ends an endpoint resolver task that ignores lifetime cancellation", async () =>
            {
                var server = new Server();
                var stalled = new TaskCompletionSource<IReadOnlyList<Uri>>(TaskCreationOptions.RunContinuationsAsynchronously);
                int calls = 0;
                var options = CallbackOptions(server);
                options.ResolveEndpoints = _ => { Interlocked.Increment(ref calls); return stalled.Task; };
                using var client = new SessionClient(options);
                var starting = client.StartAsync();
                await Until(() => Volatile.Read(ref calls) == 1);
                await TestTasks.WaitAsync(client.CloseAsync(), TimeSpan.FromSeconds(1));
                Check(!await starting && server.Logins == 0, "closed supervisor never connects from late endpoints");
                stalled.TrySetResult(new[] { new Uri("tcp://unused:1") });
            });
            await Test("reconnect does not wait for a disposed transport's cancelled receive", ReconnectStalledReceive);
            await Test("close does not wait for a disposed transport's cancelled receive", CloseStalledReceive);
            Console.WriteLine("All C# SDK checks passed");
            return 0;
        }
        catch (Exception ex) { Console.Error.WriteLine(ex); return 1; }
    }

    private static SessionOptions CallbackOptions(Server server) => new SessionOptions
    {
        Codec = server.Codec,
        Transport = server,
        ResolveEndpoints = _ => Task.FromResult<IReadOnlyList<Uri>>(new[] { new Uri("tcp://test:1") }),
        LoginParameters = _ => Task.FromResult(new Dictionary<string, object> { ["rid"] = 1L }),
        HandshakeTimeout = TimeSpan.FromMilliseconds(100),
        ReconnectDelay = TimeSpan.FromMilliseconds(10),
    };
    private sealed class Codec : IProtocolCodec
    {
        public Action Forgetting;
        public Action<Packet> Decoding;
        private long packetId;
        public readonly ConcurrentDictionary<long, (string Name, IDictionary<string, object> Body)> Requests = new ConcurrentDictionary<long, (string, IDictionary<string, object>)>();
        private readonly ConcurrentDictionary<long, Packet> replies = new ConcurrentDictionary<long, Packet>();
        public string Checksum => "test";
        public byte[] EncodeRequest(string name, IDictionary<string, object> body, long session)
        {
            Requests[session] = (name, body);
            return BitConverter.GetBytes(session);
        }
        public Packet Decode(byte[] bytes)
        {
            if (bytes.Length < 8)
            {
                throw new InvalidDataException();
            }

            var packet = replies[BitConverter.ToInt64(bytes)];
            Decoding?.Invoke(packet);
            return packet;
        }
        public void ForgetResponse(long session)
        {
            Forgetting?.Invoke();
        }
        public byte[] Response(long id, Dictionary<string, object> body, bool push = false, int padding = 0)
        {
            long n = Interlocked.Increment(ref packetId);
            // Public packet construction is useful to platform codec adapters too.
            replies[n] = new Packet { Session = id, Body = body, IsRequest = push, Name = push ? "notice" : null };
            var bytes = new byte[8 + padding];
            BitConverter.GetBytes(n).CopyTo(bytes, 0);
            return bytes;
        }
    }
    private sealed class Server : ITransport
    {
        public readonly Codec Codec = new Codec();
        public readonly ConcurrentQueue<long> Business = new ConcurrentQueue<long>();
        public Connection Current;
        public Action Connecting;
        public Task LoginSend, BusinessSend;
        public int Logins, Resumes, Pings, BurstBeforeLogin;
        public long Acked, LastPing;
        public volatile bool HoldBusiness, PushBeforeLogin, Replay, ReplayFirst, RejectResume, RejectLogin, IgnorePing, BadPingCount, BreakResume;
        public bool HoldLoginReply;
        private long sent;
        public SessionClient Client(bool fastHeartbeat = false, int limit = 256, TimeSpan? reconnectDelay = null) => new SessionClient(new SessionOptions
        {
            Codec = Codec,
            Transport = this,
            MaxPendingRequests = limit,
            ResolveEndpoints = _ => Task.FromResult<IReadOnlyList<Uri>>(new[] { new Uri("tcp://test:1") }),
            LoginParameters = _ => Task.FromResult(new Dictionary<string, object> { ["rid"] = 1L }),
            HandshakeTimeout = TimeSpan.FromMilliseconds(100),
            ReconnectDelay = reconnectDelay ?? TimeSpan.FromMilliseconds(10),
            PingInterval = TimeSpan.FromMilliseconds(fastHeartbeat ? 50 : 10000),
        });
        public Task<ITransportConnection> ConnectAsync(Uri endpoint, CancellationToken cancellation)
        {
            Connecting?.Invoke();
            Current = new Connection(this);
            return Task.FromResult<ITransportConnection>(Current);
        }
        public void Send(Connection connection, long id)
        {
            var request = Codec.Requests[id];
            if (request.Name == "login.login")
            {
                Interlocked.Increment(ref Logins);
                Interlocked.Exchange(ref sent, 0);
                if (PushBeforeLogin)
                {
                    Push(connection);
                }
                for (int i = 0; i < BurstBeforeLogin; ++i)
                    Push(connection);

                if (!HoldLoginReply)
                    connection.Reply(id, new Dictionary<string, object> { ["code"] = RejectLogin ? 22L : 0L, ["rid"] = 1L, ["nonce"] = new byte[16] });
            }
            else if (request.Name == "login.resume")
            {
                Interlocked.Increment(ref Resumes);
                if (BreakResume)
                {
                    connection.Dispose();
                    return;
                }
                if (Replay && ReplayFirst)
                {
                    Push(connection);
                }

                connection.Reply(id, new Dictionary<string, object> { ["code"] = RejectResume ? 1L : 0L, ["nonce"] = new byte[16], ["sent"] = Interlocked.Read(ref sent) });
                if (Replay && !ReplayFirst)
                {
                    Push(connection);
                }
            }
            else if (request.Name == "login.ping")
            {
                Interlocked.Exchange(ref Acked, request.Body.Integer("recv"));
                Interlocked.Exchange(ref LastPing, id);
                Interlocked.Increment(ref Pings);
                if (!IgnorePing)
                {
                    connection.Reply(id, new Dictionary<string, object> { ["sent"] = BadPingCount ? 1000L : Interlocked.Read(ref sent) });
                }
            }
            else
            {
                Business.Enqueue(id);
                if (!HoldBusiness)
                {
                    Interlocked.Increment(ref sent);
                    connection.Reply(id, new Dictionary<string, object> { ["ok"] = 1L });
                }
            }
        }
        private void Push(Connection connection)
        {
            Interlocked.Increment(ref sent);
            connection.Raw(Codec.Response(0, new Dictionary<string, object>(), true));
        }
        public void Burst(int count, int padding = 0)
        {
            for (int i = 0; i < count; ++i)
            {
                Interlocked.Increment(ref sent);
                Current.Raw(Codec.Response(0, new Dictionary<string, object>(), true, padding));
            }
        }
        public void Pong(long id) => Current.Reply(id, new Dictionary<string, object> { ["sent"] = Interlocked.Read(ref sent) });
    }
    private sealed class Connection : ITransportConnection
    {
        private readonly Server server;
        private readonly ConcurrentQueue<byte[]> queue = new ConcurrentQueue<byte[]>();
        private readonly object sync = new object();
        private TaskCompletionSource<byte[]> reader;
        private bool closed;
        public volatile bool IgnoreReceiveCancellationAndDisposal;
        public int Disposals, ReadsFinished;
        public bool HasPendingRead
        {
            get
            {
                lock (sync)
                    return reader != null;
            }
        }
        public void FailRead(Exception error)
        {
            TaskCompletionSource<byte[]> waiting;
            lock (sync)
            {
                waiting = reader;
                reader = null;
            }
            waiting?.TrySetException(error);
        }
        public Connection(Server server)
        {
            this.server = server;
        }
        public void Reply(long id, Dictionary<string, object> body) => Raw(server.Codec.Response(id, body));
        public void Raw(byte[] bytes)
        {
            TaskCompletionSource<byte[]> waiting;
            lock (sync)
            {
                waiting = reader;
                reader = null;
                if (waiting == null)
                    queue.Enqueue(bytes);
            }
            waiting?.TrySetResult(bytes);
        }
        public Task SendAsync(byte[] bytes, CancellationToken cancellation)
        {
            long id = BitConverter.ToInt64(bytes);
            string name = server.Codec.Requests[id].Name;
            Task continuation = name == "login.login" ? server.LoginSend : name == "echo" ? server.BusinessSend : null;
            server.Send(this, id);
            return continuation ?? Task.CompletedTask;
        }
        public async Task<byte[]> ReceiveAsync(CancellationToken cancellation)
        {
            TaskCompletionSource<byte[]> waiting;
            lock (sync)
            {
                if (closed)
                    throw new EndOfStreamException();
                if (queue.TryDequeue(out var bytes))
                    return bytes;
                reader = waiting = new TaskCompletionSource<byte[]>();
            }
            try
            {
                using (cancellation.Register(() => { if (!IgnoreReceiveCancellationAndDisposal) waiting.TrySetCanceled(); }))
                    return await waiting.Task.ConfigureAwait(false);
            }
            finally { Interlocked.Increment(ref ReadsFinished); }
        }
        public void Dispose()
        {
            TaskCompletionSource<byte[]> waiting;
            lock (sync)
            {
                closed = true;
                Interlocked.Increment(ref Disposals);
                waiting = IgnoreReceiveCancellationAndDisposal ? null : reader;
                if (!IgnoreReceiveCancellationAndDisposal)
                    reader = null;
            }
            waiting?.TrySetException(new EndOfStreamException());
        }
    }

    private static async Task E2e(string accountUrl, bool ws)
    {
        using var account = new AccountClient(new[] { new Uri(accountUrl) });
        string token = await account.DevLoginAsync("sdkcs" + DateTime.UtcNow.Ticks);
        Check(token != null, "dev login");
        var servers = await account.ServersAsync();
        string server = servers.First().Text("server");
        var created = await account.CreateRoleAsync(token, server, "SDK" + (DateTime.UtcNow.Ticks % 100000));
        var role = (Dictionary<string, object>)created["role"];
        var spb = File.ReadAllBytes(Environment.GetEnvironmentVariable("SKYEXT_SPB") ?? "example/build/proto/sproto.spb");
        using var client = new SkyextClient(account, spb, _ => Task.FromResult(token), !ws);
        Check(await client.EnterGameAsync(role.Integer("rid"), server), "enter game");
        var info = await client.Session.RequestAsync("role.login_info");
        Check(info.Integer("code", -1) == 0, "role info");
        Check(((Dictionary<string, object>)info["info"]).Integer("rid") == role.Integer("rid"), "exact rid");
        var nonce = client.Session.Nonce;
        var pending = client.Session.RequestAsync("mail.list");
        client.Session.Reconnect();
        Check((await pending).Integer("code", -1) == 0, "inflight request survives reconnect");
        await Until(() => client.Session.Online && !client.Session.Nonce.SequenceEqual(nonce));
        await client.Session.CloseAsync();
        Console.WriteLine("PASS real server E2E: " + (ws ? "WS" : "TCP"));
    }
}
