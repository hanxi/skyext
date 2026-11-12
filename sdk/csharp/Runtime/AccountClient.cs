using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace Skyext.Client
{
    public sealed class AccountClient : IDisposable
    {
        private readonly Uri[] hosts;
        private readonly HttpClient http;
        private readonly bool ownsHttp;
        private int cursor;

        public AccountClient(IEnumerable<Uri> hosts, HttpClient http = null)
        {
            this.hosts = hosts?.ToArray() ?? throw new ArgumentNullException(nameof(hosts));
            if (this.hosts.Length == 0 || this.hosts.Any(h => !h.IsAbsoluteUri || (h.Scheme != "http" && h.Scheme != "https")))
            {
                throw new ArgumentException("HTTP(S) account hosts are required");
            }

            this.http = http ?? new HttpClient { Timeout = TimeSpan.FromSeconds(15) };
            ownsHttp = http == null;
        }

        // Transport errors and non-200 responses rotate hosts; business errors are returned once.
        public async Task<Dictionary<string, object>> RequestAsync(HttpMethod method, string path, string token = null,
            IDictionary<string, object> body = null, CancellationToken cancellation = default)
        {
            int start = (int)((uint)Interlocked.Increment(ref cursor) % (uint)hosts.Length);
            for (int i = 0; i < hosts.Length; i++)
            {
                cancellation.ThrowIfCancellationRequested();
                var host = hosts[(start + i) % hosts.Length];
                var uri = new Uri(host.ToString().TrimEnd('/') + "/" + path.TrimStart('/'));
                try
                {
                    using (var request = new HttpRequestMessage(method, uri))
                    {
                        if (token != null)
                        {
                            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                        }

                        if (body != null)
                        {
                            request.Content = new StringContent(Json.Stringify(body), Encoding.UTF8, "application/json");
                        }

                        using (var response = await http.SendAsync(request, cancellation).ConfigureAwait(false))
                        {
                            if (response.StatusCode != HttpStatusCode.OK)
                            {
                                continue;
                            }

                            return Json.Parse(await response.Content.ReadAsStringAsync().ConfigureAwait(false)) as Dictionary<string, object>;
                        }
                    }
                }
                catch (OperationCanceledException)
                {
                    if (cancellation.IsCancellationRequested)
                    {
                        throw;
                    }
                }
                catch (HttpRequestException) { }
            }
            return null;
        }

        public async Task<string> DevLoginAsync(string account, CancellationToken cancellation = default)
        {
            var result = await RequestAsync(HttpMethod.Post, "/dev_login", body: new Dictionary<string, object> { ["account"] = account }, cancellation: cancellation).ConfigureAwait(false);
            return result.Integer("code", -1) == 0 ? result.Text("token") : null;
        }

        private async Task<IReadOnlyList<Dictionary<string, object>>> List(string path, string field, string token, CancellationToken cancellation)
        {
            var result = await RequestAsync(HttpMethod.Get, path, token, cancellation: cancellation).ConfigureAwait(false);
            if (result.Integer("code", -1) != 0)
            {
                return null;
            }

            if (!result.TryGetValue(field, out var value) || value == null)
            {
                return Array.Empty<Dictionary<string, object>>();
            }

            return ((List<object>)value).Cast<Dictionary<string, object>>().ToArray();
        }

        public Task<IReadOnlyList<Dictionary<string, object>>> ServersAsync(CancellationToken cancellation = default)
            => List("/servers", "servers", null, cancellation);
        public Task<IReadOnlyList<Dictionary<string, object>>> GatesAsync(CancellationToken cancellation = default)
            => List("/gates", "gates", null, cancellation);
        public Task<IReadOnlyList<Dictionary<string, object>>> RolesAsync(string token, string server = null, CancellationToken cancellation = default)
            => List("/roles" + (server == null ? "" : "?server=" + Uri.EscapeDataString(server)), "roles", token, cancellation);
        public Task<Dictionary<string, object>> CreateRoleAsync(string token, string server, string name, CancellationToken cancellation = default)
            => RequestAsync(HttpMethod.Post, "/create_role", token, new Dictionary<string, object> { ["server"] = server, ["name"] = name }, cancellation);

        public void Dispose()
        {
            if (ownsHttp)
            {
                http.Dispose();
            }
        }
    }

}
