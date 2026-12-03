using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Threading;
using System.Threading.Tasks;
using Skyext.Client;

internal static class TransportCases
{
    internal static async Task RunAsync()
    {
        await WithPeer(async (connection, peer) =>
        {
            var incoming = connection.ReceiveAsync(CancellationToken.None);
            await peer.WriteAsync(new byte[] { 0 });
            await peer.WriteAsync(new byte[] { 3, 0, 128, 255, 0, 1, 42 });
            Assert((await TestTasks.WaitAsync(incoming, TimeSpan.FromSeconds(2))).SequenceEqual(new byte[] { 0, 128, 255 }), "split TCP header/payload");
            Assert((await TestTasks.WaitAsync(connection.ReceiveAsync(CancellationToken.None), TimeSpan.FromSeconds(2))).SequenceEqual(new byte[] { 42 }), "coalesced next frame");
            await connection.SendAsync(new byte[] { 0, 128, 255 }, CancellationToken.None);
            var written = new byte[5];
            await TestTasks.ReadExactlyAsync(peer, written);
            Assert(written.SequenceEqual(new byte[] { 0, 3, 0, 128, 255 }), "outbound binary frame");
        });
        // A remote FIN in either part of a frame must complete the receive,
        // rather than leaving the session supervisor waiting for its reader.
        foreach (var prefix in new[] { Array.Empty<byte>(), new byte[] { 0 }, new byte[] { 0, 3, 1 } })
        {
            await WithPeer(async (connection, peer) =>
            {
                var incoming = connection.ReceiveAsync(CancellationToken.None);
                await peer.WriteAsync(prefix);
                peer.Dispose();
                await ExpectEnded(incoming, "remote EOF");
            });
            await WithPeer(async (connection, peer) =>
            {
                var incoming = connection.ReceiveAsync(CancellationToken.None);
                await peer.WriteAsync(prefix);
                connection.Dispose();
                await ExpectEnded(incoming, "local dispose");
            });
        }
        foreach (bool disposeAfterCancellation in new[] { true, false })
        {
            await WithPeer(async (connection, peer) =>
            {
                using var cancelled = new CancellationTokenSource();
                var incoming = connection.ReceiveAsync(cancelled.Token);
                cancelled.Cancel();
                if (disposeAfterCancellation)
                    connection.Dispose();
                await ExpectEnded(incoming, "receive cancellation, dispose=" + disposeAfterCancellation);
            });
        }
    }
    internal static Task RunBackpressuredSendAsync() => WithPeer(async (connection, peer) =>
    {
        var incoming = connection.ReceiveAsync(CancellationToken.None);
        using var cancellation = new CancellationTokenSource();
        var payload = new byte[65535];
        Task blocked = null;
        // The peer deliberately does not read. Wait for a write that remains
        // pending, rather than assuming how large the OS send buffer is.
        for (int i = 0; i < 512; ++i)
        {
            var sending = connection.SendAsync(payload, cancellation.Token);
            if (await Task.WhenAny(sending, Task.Delay(40)) != sending)
            {
                blocked = sending;
                break;
            }
            await sending;
        }
        Assert(blocked != null, "peer did not apply TCP backpressure");
        cancellation.Cancel();
        await ExpectEnded(blocked, "backpressured send cancellation");
        await ExpectEnded(incoming, "receive on cancelled send connection");
    });
    private static void Assert(bool value, string message)
    {
        if (!value)
            throw new Exception(message);
    }
    private static async Task ExpectEnded(Task operation, string message)
    {
        try
        {
            await TestTasks.WaitAsync(operation, TimeSpan.FromSeconds(2));
        }
        catch (TimeoutException error) { throw new Exception(message + " left its receive pending", error); }
        catch (Exception error) when (error is IOException || error is SocketException ||
            error is ObjectDisposedException || error is OperationCanceledException)
        {
            return;
        }
        throw new Exception(message + " returned a successful incomplete frame");
    }
    private static async Task WithPeer(Func<ITransportConnection, NetworkStream, Task> test)
    {
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(3));
        var listener = new TcpListener(IPAddress.Loopback, 0);
        try
        {
            listener.Start();
            var port = ((IPEndPoint)listener.LocalEndpoint).Port;
            var accepting = listener.AcceptTcpClientAsync();
            using var connection = await new SocketTransport().ConnectAsync(new Uri("tcp://127.0.0.1:" + port), deadline.Token);
            using var remote = await accepting;
            remote.ReceiveBufferSize = 1024;
            await test(connection, remote.GetStream());
        }
        finally { listener.Stop(); }
    }
}
