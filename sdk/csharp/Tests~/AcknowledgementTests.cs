using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Skyext.Client;

internal static partial class Program
{
    private static async Task AcknowledgementTests()
    {
        await Test("accepted connections that close during resume retain the prior incarnation", async () =>
        {
            var server = new Server();
            using var client = new SessionClient(CallbackOptions(server));
            int relogins = 0;
            client.StateChanged += state => { if (state == SessionState.Relogin) Interlocked.Increment(ref relogins); };
            Check(await client.StartAsync(), "login");
            server.Burst(8);
            await Until(() => client.Received == 8);
            server.HoldBusiness = true;
            var waiting = client.RequestAsync("echo");
            await Until(() => server.Business.Count == 1);
            server.BreakResume = true;
            client.Reconnect();
            await Until(() => server.Resumes >= 3);
            Check(server.Logins == 1 && relogins == 1 && client.Received == 8,
                "transport loss cannot initiate a full login on a closed connection");
            Check(!waiting.IsCompleted, "business waiting survives failed resume transports");
            server.HoldBusiness = false;
            server.BreakResume = false;
            await Until(() => client.Online);
            Check((await waiting).Integer("ok") == 1 && server.Logins == 1 && client.Received == 9,
                "restored gateway resumes the original nonce and counter");
            Check(server.Business.Count == 2 && server.Business.Distinct().Count() == 1, "pending business is resent with its original id");
            await client.CloseAsync();
        });
        await Test("passive packet bursts acknowledge before the idle heartbeat", async () =>
        {
            var server = new Server();
            using var client = new SessionClient(CallbackOptions(server));
            Check(await client.StartAsync(), "login");
            server.Burst(16);
            await Until(() => server.Pings > 0);
            Check(client.Received == 16 && Interlocked.Read(ref server.Acked) == 16 && server.Business.IsEmpty,
                "SDK acknowledges passive reception without business requests");
            await Task.Delay(80);
            Check(server.Pings == 1 && client.Received == 16, "uncounted pongs cannot trigger an acknowledgement loop");
            await client.CloseAsync();
        });
        await Test("large packet bursts acknowledge by counted wire bytes", async () =>
        {
            var server = new Server();
            using var client = new SessionClient(CallbackOptions(server));
            Check(await client.StartAsync(), "login");
            server.Burst(4, 2048);
            await Until(() => server.Pings > 0);
            Check(client.Received == 4 && Interlocked.Read(ref server.Acked) == 4,
                "byte pressure triggers before sixteen packets");
            await client.CloseAsync();
        });
        await Test("bursts coalesce while one acknowledgement is awaiting its pong", async () =>
        {
            var server = new Server { IgnorePing = true };
            var options = CallbackOptions(server);
            options.HandshakeTimeout = TimeSpan.FromSeconds(2);
            using var client = new SessionClient(options);
            Check(await client.StartAsync(), "login");
            server.Burst(16);
            await Until(() => server.Pings == 1);
            long first = Interlocked.Read(ref server.LastPing);
            server.Burst(32);
            await Until(() => client.Received == 48);
            Check(server.Pings == 1, "only one control request may be in flight");
            server.IgnorePing = false;
            server.Pong(first);
            await Until(() => server.Pings == 2);
            Check(Interlocked.Read(ref server.Acked) == 48, "pending progress is confirmed after the prior pong");
            await Task.Delay(80);
            Check(server.Pings == 2, "coalesced wake does not leak another ping");
            await client.CloseAsync();
        });
        await Test("full login resets acknowledgement progress with the receive counter", async () =>
        {
            var server = new Server();
            using var client = new SessionClient(CallbackOptions(server));
            Check(await client.StartAsync(), "login");
            server.Burst(8);
            await Until(() => client.Received == 8);
            client.InvalidateNonce();
            client.Reconnect();
            await Until(() => server.Logins == 2 && client.Online && client.Received == 0);
            server.Burst(16);
            await Until(() => server.Pings == 1);
            Check(Interlocked.Read(ref server.Acked) == 16, "new incarnation never acknowledges the old receive count");
            await client.CloseAsync();
        });
        await Test("resume acknowledges its captured progress without resetting receive counts", async () =>
        {
            var server = new Server();
            using var client = new SessionClient(CallbackOptions(server));
            Check(await client.StartAsync(), "login");
            server.Burst(8);
            await Until(() => client.Received == 8);
            client.Reconnect();
            await Until(() => server.Resumes == 1 && client.Online);
            server.Burst(8);
            await Until(() => client.Received == 16);
            await Task.Delay(40);
            Check(server.Pings == 0, "resume itself already acknowledged the first eight packets");
            server.Burst(8);
            await Until(() => server.Pings == 1);
            Check(server.Logins == 1 && Interlocked.Read(ref server.Acked) == 24, "retained counter and post-resume progress");
            await client.CloseAsync();
        });
        await Test("early handshake pushes retain their acknowledgement wake", async () =>
        {
            var server = new Server { BurstBeforeLogin = 16 };
            using var client = new SessionClient(CallbackOptions(server));
            Check(await client.StartAsync(), "login");
            await Until(() => server.Pings == 1);
            Check(client.Received == 16 && Interlocked.Read(ref server.Acked) == 16, "early pushes remain counted after login");
            await client.CloseAsync();
        });
        await Test("receive acknowledgements do not depend on application callback execution", async () =>
        {
            var server = new Server();
            var options = CallbackOptions(server);
            options.Dispatch = _ => { };
            using var client = new SessionClient(options);
            Check(await client.StartAsync(), "login");
            server.Burst(16);
            await Until(() => server.Pings == 1);
            Check(Interlocked.Read(ref server.Acked) == 16, "wire reception, not UI dispatch, drives acknowledgement");
            await client.CloseAsync();
        });
        await Test("progress-triggered pong still validates the downstream count", async () =>
        {
            var server = new Server { BadPingCount = true };
            using var client = new SessionClient(CallbackOptions(server));
            Check(await client.StartAsync(), "login");
            server.Burst(16);
            await Until(() => server.Logins == 2 && client.Online);
            Check(server.Resumes == 0 && client.Received == 0, "count mismatch invalidates the nonce and fully logs in");
            await client.CloseAsync();
        });
        await Test("closing cancels an acknowledgement wait without a later control request", async () =>
        {
            var server = new Server();
            using var client = new SessionClient(CallbackOptions(server));
            Check(await client.StartAsync(), "login");
            server.Burst(8);
            await Until(() => client.Received == 8);
            await TestTasks.WaitAsync(client.CloseAsync(), TimeSpan.FromSeconds(1));
            Check(server.Pings == 0, "closing never turns a wake into a new ping");
        });
    }
}
