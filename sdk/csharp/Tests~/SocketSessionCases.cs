using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Threading;
using System.Threading.Tasks;
using Skyext.Client;

internal static partial class Program
{
    // The codec is the same deterministic adapter used by the session tests;
    // transport, framing, socket cancellation and session supervision are real.
    private sealed class SocketPeer : IDisposable
    {
        internal readonly Codec Codec = new Codec();
        internal volatile bool Available = true, Partial;
        internal int Rejected, PartialReplies;
        private readonly TcpListener listener = new TcpListener(IPAddress.Loopback, 0);
        private readonly ConcurrentBag<TcpClient> sockets = new ConcurrentBag<TcpClient>();
        private readonly ConcurrentBag<Task> handlers = new ConcurrentBag<Task>();
        private readonly CancellationTokenSource stop = new CancellationTokenSource();
        private readonly Task accepting;
        internal SocketPeer()
        {
            listener.Start();
            accepting = Accept();
        }
        internal SessionClient Client() => new SessionClient(new SessionOptions
        {
            Codec = Codec,
            ResolveEndpoints = _ => Task.FromResult<IReadOnlyList<Uri>>(new[] {
                new Uri("tcp://127.0.0.1:" + ((IPEndPoint)listener.LocalEndpoint).Port) }),
            LoginParameters = _ => Task.FromResult(new Dictionary<string, object> { ["rid"] = 1L }),
            HandshakeTimeout = TimeSpan.FromSeconds(2),
            ReconnectDelay = TimeSpan.FromMilliseconds(10),
            PingInterval = TimeSpan.FromMinutes(1),
        });
        private async Task Accept()
        {
            try
            {
                while (!stop.IsCancellationRequested)
                {
                    var socket = await listener.AcceptTcpClientAsync().ConfigureAwait(false);
                    socket.NoDelay = true;
                    sockets.Add(socket);
                    handlers.Add(Serve(socket));
                }
            }
            catch (Exception) when (stop.IsCancellationRequested) { }
        }
        private async Task Serve(TcpClient socket)
        {
            using (socket)
            {
                try
                {
                    var stream = socket.GetStream();
                    while (!stop.IsCancellationRequested)
                    {
                        var header = new byte[2];
                        await TestTasks.ReadExactlyAsync(stream, header).ConfigureAwait(false);
                        var bytes = new byte[header[0] * 256 + header[1]];
                        await TestTasks.ReadExactlyAsync(stream, bytes).ConfigureAwait(false);
                        long id = BitConverter.ToInt64(bytes, 0);
                        var request = Codec.Requests[id];
                        Dictionary<string, object> body;
                        if (request.Name == "login.login" || request.Name == "login.resume")
                        {
                            bool allowed = Available;
                            if (!allowed)
                                Interlocked.Increment(ref Rejected);
                            body = new Dictionary<string, object>
                            {
                                ["code"] = allowed ? 0L : 22L,
                                ["rid"] = 1L,
                                ["nonce"] = new byte[16]
                            };
                        }
                        else
                            body = new Dictionary<string, object> { ["ok"] = 1L };
                        var payload = Codec.Response(id, body);
                        var frame = new byte[payload.Length + 2];
                        frame[0] = (byte)(payload.Length >> 8);
                        frame[1] = (byte)payload.Length;
                        Array.Copy(payload, 0, frame, 2, payload.Length);
                        if (Partial && request.Name == "echo")
                        {
                            // Leave a header and partial payload pending until
                            // the client aborts this connection for full login.
                            await stream.WriteAsync(frame, 0, 3).ConfigureAwait(false);
                            Interlocked.Increment(ref PartialReplies);
                        }
                        else
                            await stream.WriteAsync(frame, 0, frame.Length).ConfigureAwait(false);
                    }
                }
                catch (Exception error) when (error is IOException || error is SocketException || error is ObjectDisposedException) { }
            }
        }
        public void Dispose()
        {
            stop.Cancel();
            listener.Stop();
            foreach (var socket in sockets)
                socket.Dispose();
        }
        internal async Task Drain()
        {
            Dispose();
            await TestTasks.WaitAsync(accepting, TimeSpan.FromSeconds(3));
            await TestTasks.WaitAsync(Task.WhenAll(handlers.ToArray()), TimeSpan.FromSeconds(3));
        }
    }
    private static async Task SocketSessionRecovery()
    {
        using var first = new SocketPeer();
        using var second = new SocketPeer();
        using var a = first.Client();
        using var b = second.Client();
        var started = await TestTasks.WaitAsync(Task.WhenAll(a.StartAsync(), b.StartAsync()), TimeSpan.FromSeconds(5));
        Check(started[0] && started[1], "both real TCP sessions log in");
        var status = a.Diagnostics;
        Check(status.Online && !status.Closing && status.SupervisorFault == null, "diagnostics observe a usable session");
        for (int iteration = 0; iteration < 24; ++iteration)
        {
            first.Partial = second.Partial = true;
            int x = first.PartialReplies, y = second.PartialReplies;
            var pendingA = a.RequestAsync("echo");
            var pendingB = b.RequestAsync("echo");
            await WaitSocketState(() => first.PartialReplies > x && second.PartialReplies > y,
                a, b, "partial replies at cycle " + iteration);
            first.Available = second.Available = false;
            x = first.Rejected;
            y = second.Rejected;
            a.InvalidateNonce();
            b.InvalidateNonce();
            a.Reconnect();
            b.Reconnect();
            await WaitSocketState(() => first.Rejected >= x + 3 && second.Rejected >= y + 3,
                a, b, "rejected logins at cycle " + iteration);
            first.Partial = second.Partial = false;
            first.Available = second.Available = true;
            await WaitSocketState(() => a.Online && b.Online, a, b, "both online at cycle " + iteration);
            Check(await TestTasks.WaitAsync(pendingA, TimeSpan.FromSeconds(3)) == null &&
                await TestTasks.WaitAsync(pendingB, TimeSpan.FromSeconds(3)) == null,
                "full login ends the previous incarnation's pending calls");
            var replies = await TestTasks.WaitAsync(Task.WhenAll(a.RequestAsync("echo"), b.RequestAsync("echo")), TimeSpan.FromSeconds(3));
            Check(replies[0].Integer("ok") == 1 && replies[1].Integer("ok") == 1, "both recovered TCP sessions remain usable");
        }
        await TestTasks.WaitAsync(Task.WhenAll(a.CloseAsync(), b.CloseAsync()), TimeSpan.FromSeconds(3));
        Check(a.Diagnostics.Closing && a.Diagnostics.Supervisor == "stopped" &&
            !a.Diagnostics.Online && a.Diagnostics.PendingRequests == 0, "diagnostics observe fully drained close");
        Check(status.Online && !status.Closing, "diagnostics snapshots cannot change after capture");
        await first.Drain();
        await second.Drain();
    }
    private static async Task WaitSocketState(Func<bool> ready, SessionClient first, SessionClient second, string label)
    {
        try
        {
            await Until(ready);
        }
        catch (Exception error)
        {
            throw new Exception(label + "; first=" + SocketState(first) + "; second=" + SocketState(second), error);
        }
    }
    private static string SocketState(SessionClient session)
    {
        var s = session.Diagnostics;
        return s.Supervisor + "/" + s.Reader + "/" + s.Sender + " online=" + s.Online +
            " cancelled=" + s.ConnectionCancelled + " pending=" + s.PendingRequests + " fault=" + s.SupervisorFault;
    }
}
