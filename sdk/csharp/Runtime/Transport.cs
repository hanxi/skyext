using System;
using System.IO;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Threading;
using System.Threading.Tasks;

namespace Skyext.Client
{
    public interface ITransportConnection : IDisposable
    {
        Task<byte[]> ReceiveAsync(CancellationToken cancellation);
        Task SendAsync(byte[] bytes, CancellationToken cancellation);
    }
    public interface ITransport
    {
        Task<ITransportConnection> ConnectAsync(Uri endpoint, CancellationToken cancellation);
    }
    public sealed class SocketTransport : ITransport
    {
        public async Task<ITransportConnection> ConnectAsync(Uri endpoint, CancellationToken cancellation)
        {
            if (endpoint.Scheme == "tcp")
            {
                var client = new TcpClient { NoDelay = true };
                try
                {
                    using (cancellation.Register(client.Close))
                    {
                        await client.ConnectAsync(endpoint.Host, endpoint.Port).ConfigureAwait(false);
                    }

                    cancellation.ThrowIfCancellationRequested();
                    return new TcpConnection(client);
                }
                catch { client.Dispose(); throw; }
            }
            if (endpoint.Scheme != "ws" && endpoint.Scheme != "wss")
            {
                throw new ArgumentException("Unsupported endpoint scheme");
            }

            var socket = new ClientWebSocket();
            try
            {
                await socket.ConnectAsync(endpoint, cancellation).ConfigureAwait(false);
                return new WsConnection(socket);
            }
            catch { socket.Dispose(); throw; }
        }
        private sealed class TcpConnection : ITransportConnection
        {
            private readonly TcpClient client; private readonly NetworkStream stream;
            public TcpConnection(TcpClient client)
            {
                this.client = client;
                stream = client.GetStream();
            }
            private async Task Read(byte[] bytes)
            {
                int offset = 0;
                while (offset < bytes.Length)
                {
                    int n = await stream.ReadAsync(bytes, offset, bytes.Length - offset, CancellationToken.None).ConfigureAwait(false);
                    if (n == 0)
                    {
                        throw new EndOfStreamException();
                    }

                    offset += n;
                }
            }
            public async Task<byte[]> ReceiveAsync(CancellationToken cancellation)
            {
                cancellation.ThrowIfCancellationRequested();
                // Mono can leave its TCP I/O task pending when its token is
                // cancelled.
                // Abort the connection instead, so every outstanding I/O ends.
                using (cancellation.Register(Dispose))
                {
                    try
                    {
                        var header = new byte[2];
                        await Read(header).ConfigureAwait(false);
                        int length = header[0] << 8 | header[1];
                        if (length == 0)
                        {
                            throw new InvalidDataException("Empty TCP packet");
                        }

                        var bytes = new byte[length];
                        await Read(bytes).ConfigureAwait(false);
                        cancellation.ThrowIfCancellationRequested();
                        return bytes;
                    }
                    catch (Exception) when (cancellation.IsCancellationRequested)
                    {
                        throw new OperationCanceledException(cancellation);
                    }
                }
            }
            public async Task SendAsync(byte[] bytes, CancellationToken cancellation)
            {
                if (bytes.Length == 0 || bytes.Length > ushort.MaxValue)
                {
                    throw new InvalidDataException("TCP packet must contain 1..65535 bytes");
                }

                var frame = new byte[bytes.Length + 2];
                frame[0] = (byte)(bytes.Length >> 8);
                frame[1] = (byte)bytes.Length;
                Buffer.BlockCopy(bytes, 0, frame, 2, bytes.Length);
                cancellation.ThrowIfCancellationRequested();
                using (cancellation.Register(Dispose))
                {
                    try
                    {
                        await stream.WriteAsync(frame, 0, frame.Length, CancellationToken.None).ConfigureAwait(false);
                        cancellation.ThrowIfCancellationRequested();
                    }
                    catch (Exception) when (cancellation.IsCancellationRequested)
                    {
                        throw new OperationCanceledException(cancellation);
                    }
                }
            }
            public void Dispose() => client.Dispose();
        }
        private sealed class WsConnection : ITransportConnection
        {
            private readonly ClientWebSocket socket;
            public WsConnection(ClientWebSocket socket)
            {
                this.socket = socket;
            }
            public async Task<byte[]> ReceiveAsync(CancellationToken cancellation)
            {
                var buffer = new byte[4096];
                using (var output = new MemoryStream())
                {
                    while (true)
                    {
                        var result = await socket.ReceiveAsync(new ArraySegment<byte>(buffer), cancellation).ConfigureAwait(false);
                        if (result.MessageType == WebSocketMessageType.Close)
                        {
                            throw new EndOfStreamException();
                        }

                        if (result.MessageType != WebSocketMessageType.Binary)
                        {
                            throw new InvalidDataException("Expected binary WebSocket frame");
                        }

                        if (output.Length + result.Count > 256 * 1024)
                        {
                            throw new InvalidDataException("WebSocket packet exceeds 256 KiB");
                        }

                        output.Write(buffer, 0, result.Count);
                        if (result.EndOfMessage)
                        {
                            return output.ToArray();
                        }
                    }
                }
            }
            public Task SendAsync(byte[] bytes, CancellationToken cancellation)
                => socket.SendAsync(new ArraySegment<byte>(bytes), WebSocketMessageType.Binary, true, cancellation);
            public void Dispose()
            {
                socket.Abort();
                socket.Dispose();
            }
        }
    }
}
