using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;

namespace Skyext.Client
{
    public enum SessionState
    {
        Offline, Relogin, Online
    }

    public sealed class SessionOptions
    {
        public IProtocolCodec Codec
        {
            get; set;
        }
        public ITransport Transport { get; set; } = new SocketTransport();
        public Func<CancellationToken, Task<IReadOnlyList<Uri>>> ResolveEndpoints
        {
            get; set;
        }
        public Func<CancellationToken, Task<Dictionary<string, object>>> LoginParameters
        {
            get; set;
        }
        public TimeSpan ConnectTimeout { get; set; } = TimeSpan.FromSeconds(5);
        public TimeSpan HandshakeTimeout { get; set; } = TimeSpan.FromSeconds(5);
        public TimeSpan ReconnectDelay { get; set; } = TimeSpan.FromSeconds(1);
        public TimeSpan PingInterval { get; set; } = TimeSpan.FromSeconds(15);
        public int PingTolerance { get; set; } = 2;
        public int MaxPendingRequests { get; set; } = 256;
        // Defaults to the SynchronizationContext captured by the constructor (Unity main thread).
        public Action<Action> Dispatch
        {
            get; set;
        }
    }

    public sealed class SessionClient : IDisposable
    {
        private sealed class Reply
        {
            public Dictionary<string, object> Body;
            public long Received;
        }
        private sealed class Pending
        {
            public string Name;
            public Dictionary<string, object> Body;
            public TaskCompletionSource<Reply> Completion = new TaskCompletionSource<Reply>(TaskCreationOptions.RunContinuationsAsynchronously);
        }
        private readonly SessionOptions options;
        private readonly object sync = new object();
        private readonly Dictionary<long, Pending> pending = new Dictionary<long, Pending>();
        private readonly HashSet<long> controls = new HashSet<long>();
        private readonly SemaphoreSlim sends = new SemaphoreSlim(1, 1);
        private readonly SemaphoreSlim wake = new SemaphoreSlim(0, 1);
        private readonly CancellationTokenSource stop = new CancellationTokenSource();
        private readonly Action<Action> dispatch;
        private ITransportConnection connection;
        private CancellationTokenSource connectionStop;
        private long nextRequest, received, roleId, nonceVersion;
        private long receivedBytes, pingReceived, pingBytes;
        private TaskCompletionSource<bool> progress = NewProgress();
        private byte[] nonce;
        private bool online, started, closed;
        private Task run;
        private volatile string supervisorStage = "created", readerStage = "idle", senderStage = "idle";
        private readonly TaskCompletionSource<bool> initial = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);

        private static TaskCompletionSource<bool> NewProgress() =>
            new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);

        // Called under sync. Control replies do not consume replay capacity.
        private void CountReceived(int bytes)
        {
            ++received;
            receivedBytes += bytes;
            if (received - pingReceived >= 16 || receivedBytes - pingBytes >= 8192)
                progress.TrySetResult(true);
        }

        private void MarkProgress()
        {
            pingReceived = received;
            pingBytes = receivedBytes;
            progress = NewProgress();
        }

        public event Action<SessionState> StateChanged;
        public event Action<string, Dictionary<string, object>> Push;
        public event Action<Exception> Error;

        public SessionDiagnostics Diagnostics
        {
            get
            {
                lock (sync)
                {
                    return new SessionDiagnostics
                    {
                        Supervisor = supervisorStage,
                        Reader = readerStage,
                        Sender = senderStage,
                        SupervisorTask = run?.Status.ToString() ?? "not-started",
                        SupervisorFault = run?.Exception?.GetBaseException().GetType().Name,
                        Online = online,
                        Closing = closed,
                        PendingRequests = pending.Count,
                        ConnectionCancelled = connectionStop?.IsCancellationRequested ?? false,
                    };
                }
            }
        }

        public SessionClient(SessionOptions options)
        {
            this.options = options ?? throw new ArgumentNullException(nameof(options));
            if (options.Codec == null || options.Transport == null || options.ResolveEndpoints == null || options.LoginParameters == null)
            {
                throw new ArgumentException("Codec, transport, endpoints and login parameters are required");
            }

            if (options.PingTolerance < 1 || options.MaxPendingRequests < 1 || options.PingInterval <= TimeSpan.Zero
                || options.HandshakeTimeout <= TimeSpan.Zero || options.ConnectTimeout <= TimeSpan.Zero || options.ReconnectDelay < TimeSpan.Zero)
            {
                throw new ArgumentException("Invalid session limits");
            }

            var context = SynchronizationContext.Current;
            dispatch = options.Dispatch ?? (action => { if (context == null) { action(); } else { context.Post(_ => action(), null); } });
        }

        public bool Online
        {
            get
            {
                lock (sync)
                {
                    return online;
                }
            }
        }
        public long Received
        {
            get
            {
                lock (sync)
                {
                    return received;
                }
            }
        }
        public long RoleId
        {
            get
            {
                lock (sync)
                {
                    return roleId;
                }
            }
        }
        public byte[] Nonce
        {
            get
            {
                lock (sync)
                {
                    return nonce == null ? null : (byte[])nonce.Clone();
                }
            }
        }

        public Task<bool> StartAsync()
        {
            lock (sync)
            {
                if (started || closed)
                {
                    throw new InvalidOperationException("Session can only be started once");
                }

                started = true;
                run = Task.Run(Supervise);
            }
            return initial.Task;
        }

        public async Task<Dictionary<string, object>> RequestAsync(string name, IDictionary<string, object> body = null,
            CancellationToken cancellation = default)
        {
            var result = await Request(name, body, null, cancellation).ConfigureAwait(false);
            return result?.Body;
        }

        public void Reconnect()
        {
            ITransportConnection current;
            lock (sync)
            {
                current = connection;
            }

            Drop(current);
            Signal();
        }

        public void InvalidateNonce()
        {
            lock (sync)
            {
                ++nonceVersion;
                nonce = null;
            }
        }

        public void Dispose()
        {
            ITransportConnection current;
            lock (sync)
            {
                if (closed)
                {
                    return;
                }

                closed = true;
                current = connection;
                FailPending(false);
            }
            stop.Cancel();
            Drop(current);
            initial.TrySetResult(false);
            Signal();
        }

        public async Task CloseAsync()
        {
            Dispose();
            Task task;
            lock (sync)
            {
                task = run;
            }

            if (task != null)
            {
                await task.ConfigureAwait(false);
            }
        }

        private static bool IsControl(string name) => name == "login.login" || name == "login.resume" || name == "login.ping";

        private void Notify(Action callback)
        {
            try
            {
                dispatch(() => { try { callback(); } catch (Exception ex) { try { Error?.Invoke(ex); } catch { } } });
            }
            catch (Exception ex) { try { Error?.Invoke(ex); } catch { } }
        }

        private void Signal()
        {
            try
            {
                wake.Release();
            }
            catch (SemaphoreFullException) { }
        }

        private void Drop(ITransportConnection current)
        {
            CancellationTokenSource cancellation;
            lock (sync)
            {
                if (current == null || connection != current)
                {
                    return;
                }

                connection = null;
                online = false;
                cancellation = connectionStop;
                FailPending(true);
                controls.Clear();
            }
            // The supervisor can drain and dispose this cycle after we detach
            // it above. In that case there is no remaining work to cancel.
            try
            {
                cancellation?.Cancel();
            }
            catch (ObjectDisposedException) { }
            current.Dispose();
            Notify(() => StateChanged?.Invoke(SessionState.Offline));
            // Reader/handshake completion already wakes the supervisor. Only
            // explicit Reconnect/Dispose should bypass the retry delay.
        }

        // Caller holds sync. Handshakes belong to a connection; business requests survive resumption.
        private void FailPending(bool controlsOnly)
        {
            foreach (var pair in pending.ToArray())
            {
                if (controlsOnly && !IsControl(pair.Value.Name))
                {
                    continue;
                }

                pending.Remove(pair.Key);
                options.Codec.ForgetResponse(pair.Key);
                pair.Value.Completion.TrySetResult(null);
            }
        }

        private async Task<Reply> Request(string name, IDictionary<string, object> body, TimeSpan? timeout, CancellationToken cancellation)
        {
            cancellation.ThrowIfCancellationRequested();
            Pending request;
            long id;
            byte[] bytes;
            ITransportConnection current;
            lock (sync)
            {
                if (closed || !started)
                {
                    return null;
                }

                int limit = options.MaxPendingRequests + (IsControl(name) ? 8 : 0);
                if (pending.Count >= limit)
                {
                    throw new InvalidOperationException("Pending request limit reached");
                }

                if (nextRequest == long.MaxValue)
                {
                    throw new InvalidOperationException("Request id exhausted");
                }

                id = ++nextRequest;
                request = new Pending { Name = name, Body = body == null ? null : new Dictionary<string, object>(body) };
                bytes = options.Codec.EncodeRequest(name, request.Body, id);
                pending.Add(id, request);
                if (IsControl(name))
                {
                    controls.Add(id);
                }

                current = connection;
            }
            using (var expiry = CancellationTokenSource.CreateLinkedTokenSource(cancellation, stop.Token))
            {
                if (timeout.HasValue)
                {
                    expiry.CancelAfter(timeout.Value);
                }

                using (expiry.Token.Register(() =>
                {
                    lock (sync)
                    {
                        if (pending.Remove(id))
                        {
                            options.Codec.ForgetResponse(id);
                            request.Completion.TrySetResult(null);
                        }
                    }
                }))
                {
                    if (current != null && !request.Completion.Task.IsCompleted)
                    {
                        // Completion owns reply/timeout/cancellation. Waiting
                        // for a backpressured send here would prevent those
                        // outcomes from ending the caller's wait. Send handles
                        // its own failures and the connection owns its token.
                        _ = Send(current, bytes);
                    }

                    return await request.Completion.Task.ConfigureAwait(false);
                }
            }
        }

        private async Task Send(ITransportConnection current, byte[] bytes)
        {
            try
            {
                senderStage = "send-gate";
                await sends.WaitAsync(stop.Token).ConfigureAwait(false);
                try
                {
                    CancellationToken token;
                    lock (sync)
                    {
                        if (connection != current)
                        {
                            return;
                        }

                        token = connectionStop.Token;
                    }
                    senderStage = "send";
                    await current.SendAsync(bytes, token).ConfigureAwait(false);
                }
                finally { sends.Release(); }
            }
            catch (OperationCanceledException) { Drop(current); }
            catch (Exception ex) { Notify(() => Error?.Invoke(ex)); Drop(current); }
            finally { senderStage = "idle"; }
        }

        private async Task Read(ITransportConnection current, CancellationToken cancellation)
        {
            try
            {
                while (!cancellation.IsCancellationRequested)
                {
                    readerStage = "receive";
                    var bytes = await AwaitOperation(current.ReceiveAsync(cancellation), cancellation).ConfigureAwait(false);
                    readerStage = "decode";
                    Packet packet = null;
                    lock (sync)
                    {
                        if (connection != current)
                        {
                            return;
                        }

                        try
                        {
                            packet = options.Codec.Decode(bytes);
                        }
                        catch { CountReceived(bytes.Length); continue; }
                        if (packet == null)
                        {
                            CountReceived(bytes.Length);
                            continue;
                        }
                        if (packet.IsRequest)
                        {
                            CountReceived(bytes.Length);
                        }
                        else
                        {
                            bool control = controls.Remove(packet.Session);
                            if (!control)
                            {
                                CountReceived(bytes.Length);
                            }

                            if (pending.TryGetValue(packet.Session, out var item))
                            {
                                pending.Remove(packet.Session);
                                item.Completion.TrySetResult(new Reply { Body = packet.Body, Received = received });
                            }
                        }
                    }
                    if (packet.IsRequest)
                    {
                        Notify(() => Push?.Invoke(packet.Name, packet.Body));
                    }
                }
            }
            catch (OperationCanceledException) { }
            catch (Exception ex)
            {
                if (!cancellation.IsCancellationRequested)
                {
                    Notify(() => Error?.Invoke(ex));
                }
            }
            finally { readerStage = "drop"; Drop(current); readerStage = "idle"; }
        }

        private static async Task<T> AwaitOperation<T>(Task<T> task, CancellationToken cancellation)
        {
            if (task == null)
                throw new InvalidOperationException("Session operation returned no task");
            var cancelled = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
            using (cancellation.Register(() => cancelled.TrySetResult(true)))
            {
                if (await Task.WhenAny(task, cancelled.Task).ConfigureAwait(false) != task || cancellation.IsCancellationRequested)
                {
                    // Providers still own their I/O. A late failure must be
                    // observed, while its result cannot enter a newer cycle.
                    _ = task.ContinueWith(late => { _ = late.Exception; },
                        CancellationToken.None, TaskContinuationOptions.OnlyOnFaulted | TaskContinuationOptions.ExecuteSynchronously,
                        TaskScheduler.Default);
                    throw new OperationCanceledException(cancellation);
                }
            }
            return await task.ConfigureAwait(false);
        }

        private async Task<bool> Establish(CancellationToken cancellation)
        {
            byte[] savedNonce;
            long savedRole, savedReceived;
            long version;
            lock (sync)
            {
                savedNonce = nonce;
                savedRole = roleId;
                savedReceived = received;
                version = nonceVersion;
                // Resume acknowledges this exact prefix; later replay keeps its wake.
                MarkProgress();
            }
            if (savedNonce != null)
            {
                var reply = await Request("login.resume", new Dictionary<string, object>
                {
                    ["rid"] = savedRole,
                    ["nonce"] = savedNonce,
                    ["recv"] = savedReceived
                }, options.HandshakeTimeout, cancellation).ConfigureAwait(false);
                if (reply?.Body != null && reply.Body.Integer("code", -1) == 0 && reply.Body.Bytes("nonce")?.Length == 16)
                {
                    lock (sync)
                    {
                        // An explicit full-login request may invalidate the
                        // nonce after this response was decoded but before its
                        // continuation runs. Never restore that incarnation.
                        if (nonceVersion != version)
                            return false;
                        nonce = reply.Body.Bytes("nonce");
                        online = connection != null;
                    }
                    KeyValuePair<long, Pending>[] waiting;
                    lock (sync)
                    {
                        waiting = pending.Where(p => !IsControl(p.Value.Name)).OrderBy(p => p.Key).ToArray();
                    }

                    foreach (var pair in waiting)
                    {
                        byte[] bytes;
                        ITransportConnection current;
                        lock (sync)
                        {
                            if (!pending.ContainsKey(pair.Key))
                            {
                                continue;
                            }

                            bytes = options.Codec.EncodeRequest(pair.Value.Name, pair.Value.Body, pair.Key);
                            current = connection;
                        }
                        if (current != null)
                        {
                            await Send(current, bytes).ConfigureAwait(false);
                        }
                    }
                    return Online;
                }
            }
            lock (sync)
            {
                // An accepted socket may close before the resume reply (e.g. a
                // forwarding endpoint whose upstream is down). Retry on a new
                // connection; never discard the incarnation on a dead one.
                if (connection == null || cancellation.IsCancellationRequested || nonceVersion != version)
                    return false;
                nonce = null;
                received = 0;
                receivedBytes = 0;
                MarkProgress();
                FailPending(false);
            }
            Notify(() => StateChanged?.Invoke(SessionState.Relogin));
            var parameters = await AwaitOperation(options.LoginParameters(cancellation), cancellation).ConfigureAwait(false);
            if (parameters == null)
            {
                return false;
            }

            var login = await Request("login.login", parameters, options.HandshakeTimeout, cancellation).ConfigureAwait(false);
            if (login?.Body == null || login.Body.Integer("code", -1) != 0 || login.Body.Bytes("nonce")?.Length != 16)
            {
                return false;
            }

            lock (sync)
            {
                if (nonceVersion != version)
                    return false;
                roleId = login.Body.Integer("rid");
                nonce = login.Body.Bytes("nonce");
                online = connection != null;
                // Counter reset happens before login, so early pushes are retained.
            }
            return Online;
        }

        private async Task Heartbeat(ITransportConnection current, CancellationToken cancellation)
        {
            int missed = 0;
            while (!cancellation.IsCancellationRequested)
            {
                Task signal;
                lock (sync)
                {
                    signal = progress.Task;
                }
                using (var timer = CancellationTokenSource.CreateLinkedTokenSource(cancellation))
                {
                    var idle = Task.Delay(options.PingInterval, timer.Token);
                    await Task.WhenAny(idle, signal).ConfigureAwait(false);
                    timer.Cancel();
                }
                cancellation.ThrowIfCancellationRequested();
                long count;
                lock (sync)
                {
                    if (connection != current || !online)
                        return;
                    count = received;
                    // One in-flight ping; arrivals during it coalesce into the next wake.
                    MarkProgress();
                }

                var reply = await Request("login.ping", new Dictionary<string, object> { ["recv"] = count }, options.HandshakeTimeout, cancellation).ConfigureAwait(false);
                if (reply?.Body == null)
                {
                    if (++missed >= options.PingTolerance)
                    {
                        Drop(current);
                        return;
                    }
                    continue;
                }
                missed = 0;
                if (reply.Body.Integer("sent", -1) != reply.Received)
                {
                    InvalidateNonce();
                    Drop(current);
                    return;
                }
            }
        }

        private async Task Supervise()
        {
            while (!stop.IsCancellationRequested)
            {
                ITransportConnection current = null;
                Task reader = null, heartbeat = null;
                CancellationTokenSource cycle = null;
                try
                {
                    supervisorStage = "resolve";
                    var endpoints = await AwaitOperation(options.ResolveEndpoints(stop.Token), stop.Token).ConfigureAwait(false);
                    foreach (var endpoint in endpoints)
                    {
                        using (var connect = CancellationTokenSource.CreateLinkedTokenSource(stop.Token))
                        {
                            connect.CancelAfter(options.ConnectTimeout);
                            try
                            {
                                supervisorStage = "connect";
                                current = await options.Transport.ConnectAsync(endpoint, connect.Token).ConfigureAwait(false);
                                break;
                            }
                            catch (Exception ex) { if (stop.IsCancellationRequested) { throw; } Notify(() => Error?.Invoke(ex)); }
                        }
                    }
                    if (current != null)
                    {
                        cycle = CancellationTokenSource.CreateLinkedTokenSource(stop.Token);
                        lock (sync)
                        {
                            connection = current;
                            connectionStop = cycle;
                        }
                        reader = Read(current, cycle.Token);
                        supervisorStage = "establish";
                        bool success = await Establish(cycle.Token).ConfigureAwait(false);
                        initial.TrySetResult(success);
                        if (success)
                        {
                            Notify(() => StateChanged?.Invoke(SessionState.Online));
                            heartbeat = Heartbeat(current, cycle.Token);
                            supervisorStage = "online";
                            await Task.WhenAny(reader, heartbeat).ConfigureAwait(false);
                        }
                    }
                    else
                    {
                        initial.TrySetResult(false);
                    }
                }
                catch (OperationCanceledException) { }
                catch (Exception ex) { initial.TrySetResult(false); Notify(() => Error?.Invoke(ex)); }
                finally
                {
                    supervisorStage = "drop";
                    Drop(current);
                    supervisorStage = "cancel-cycle";
                    cycle?.Cancel();
                    if (reader != null)
                    {
                        try
                        {
                            supervisorStage = "drain-reader";
                            await reader.ConfigureAwait(false);
                        }
                        catch (OperationCanceledException) { }
                    }

                    if (heartbeat != null)
                    {
                        try
                        {
                            supervisorStage = "drain-heartbeat";
                            await heartbeat.ConfigureAwait(false);
                        }
                        catch (OperationCanceledException) { }
                    }

                    cycle?.Dispose();
                }
                if (!stop.IsCancellationRequested)
                {
                    try
                    {
                        supervisorStage = "reconnect-delay";
                        await wake.WaitAsync(options.ReconnectDelay, stop.Token).ConfigureAwait(false);
                    }
                    catch (OperationCanceledException) { }
                }
            }
            supervisorStage = "stopped";
            initial.TrySetResult(false);
        }
    }
}
