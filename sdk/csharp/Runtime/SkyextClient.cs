using System;
using System.Collections.Generic;
using System.Threading;
using System.Threading.Tasks;

namespace Skyext.Client
{
    public sealed class SkyextClient : IDisposable
    {
        private readonly Func<CancellationToken, Task<string>> tokenProvider;
        private readonly SessionOptions options;
        private readonly bool preferTcp;
        private long selectedRole;
        private string selectedServer;
        private int entered;
        public AccountClient Account
        {
            get;
        }
        public SessionClient Session
        {
            get;
        }

        public SkyextClient(AccountClient account, byte[] spb, Func<CancellationToken, Task<string>> tokenProvider,
            bool preferTcp = true, SessionOptions sessionOptions = null)
        {
            Account = account ?? throw new ArgumentNullException(nameof(account));
            this.tokenProvider = tokenProvider ?? throw new ArgumentNullException(nameof(tokenProvider));
            this.preferTcp = preferTcp;
            options = sessionOptions ?? new SessionOptions();
            options.Codec = new SprotoCodec(spb);
            options.ResolveEndpoints = async cancellation =>
            {
                var gates = await Account.GatesAsync(cancellation).ConfigureAwait(false);
                var endpoints = new List<Uri>();
                foreach (var gate in gates ?? Array.Empty<Dictionary<string, object>>())
                {
                    string address = preferTcp ? gate.Text("tcp_addr") : gate.Text("ws_url");
                    if (!string.IsNullOrEmpty(address))
                    {
                        endpoints.Add(new Uri(preferTcp ? "tcp://" + address : address));
                    }
                }
                return endpoints;
            };
            options.LoginParameters = async cancellation => new Dictionary<string, object>
            {
                ["rid"] = selectedRole,
                ["server"] = selectedServer,
                ["token"] = await tokenProvider(cancellation).ConfigureAwait(false),
                ["proto_checksum"] = options.Codec.Checksum,
            };
            Session = new SessionClient(options);
        }

        public Task<bool> EnterGameAsync(long rid, string server)
        {
            if (rid <= 0 || string.IsNullOrEmpty(server))
            {
                throw new ArgumentException("A positive role id and server are required");
            }
            if (Interlocked.Exchange(ref entered, 1) != 0)
            {
                throw new InvalidOperationException("EnterGameAsync can only be called once");
            }
            selectedRole = rid;
            selectedServer = server;
            return Session.StartAsync();
        }

        public void Dispose() => Session?.Dispose();
    }
}
