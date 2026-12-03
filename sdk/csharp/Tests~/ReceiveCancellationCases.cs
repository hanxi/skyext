using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using Skyext.Client;

internal static partial class Program
{
    private static async Task ReceiveDeadline(SessionClient client, Task task)
    {
        try
        {
            await TestTasks.WaitAsync(task, TimeSpan.FromSeconds(2));
        }
        catch (TimeoutException error)
        {
            var d = client.Diagnostics;
            throw new TimeoutException($"Receive wait: supervisor={d.Supervisor}, reader={d.Reader}, cancelled={d.ConnectionCancelled}, pending={d.PendingRequests}", error);
        }
    }

    private static async Task ReconnectStalledReceive()
    {
        var server = new Server { HoldBusiness = true };
        using var client = server.Client();
        Check(await client.StartAsync(), "initial login");
        var previous = server.Current;
        await Until(() => previous.HasPendingRead);
        previous.IgnoreReceiveCancellationAndDisposal = true;
        int notices = 0;
        client.Push += (_, __) => ++notices;
        try
        {
            var pending = client.RequestAsync("echo");
            await Until(() => server.Business.Count == 1);
            server.HoldBusiness = false;
            client.Reconnect();
            await ReceiveDeadline(client, Until(() => client.Online && server.Current != previous));
            Check((await pending).Integer("ok") == 1, "original request completes on resumed connection");
            Check(server.Logins == 1 && server.Resumes == 1 && previous.Disposals > 0,
                "old connection disposed; reconnect preserves the session");
            Check(server.Business.First() == server.Business.Last(), "original request id preserved");
            long received = client.Received;
            int finished = previous.ReadsFinished;
            previous.Raw(server.Codec.Response(0, new Dictionary<string, object>(), true));
            await Until(() => previous.ReadsFinished > finished);
            Check((await client.RequestAsync("echo")).Integer("ok") == 1, "fresh reader continues after old receive completes");
            Check(client.Received == received + 1 && notices == 0,
                "late frame from disposed connection cannot count or notify");
        }
        finally
        {
            previous.FailRead(new InvalidOperationException("late receive failure"));
            await TestTasks.WaitAsync(client.CloseAsync(), TimeSpan.FromSeconds(2));
        }
    }

    private static async Task CloseStalledReceive()
    {
        var server = new Server();
        using var client = server.Client();
        Check(await client.StartAsync(), "initial login");
        var previous = server.Current;
        await Until(() => previous.HasPendingRead);
        previous.IgnoreReceiveCancellationAndDisposal = true;
        try
        {
            await ReceiveDeadline(client, client.CloseAsync());
            Check(previous.Disposals > 0 && previous.HasPendingRead,
                "transport was disposed even though its I/O task has not ended");
            Check(!client.Online && client.Diagnostics.Supervisor == "stopped",
                "closed supervisor does not remain in reader drain");
        }
        finally
        {
            previous.FailRead(new InvalidOperationException("late receive failure"));
            await TestTasks.WaitAsync(client.CloseAsync(), TimeSpan.FromSeconds(2));
        }
    }
}
