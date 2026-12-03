using System;
using System.Threading;
using System.Threading.Tasks;
using Skyext.Client;

internal static partial class Program
{
    private static TaskCompletionSource<bool> SendGate() =>
        new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);

    private static async Task CancelActiveSend()
    {
        var server = new Server { HoldBusiness = true };
        var gate = SendGate();
        server.BusinessSend = gate.Task;
        using var client = server.Client();
        Check(await client.StartAsync(), "login");
        using var cancellation = new CancellationTokenSource();
        var request = client.RequestAsync("echo", cancellation: cancellation.Token);
        await Until(() => server.Business.Count == 1);
        bool completed;
        try
        {
            cancellation.Cancel();
            completed = await Task.WhenAny(request, Task.Delay(300)) == request;
            Check(client.Online, "single request cancellation leaves its session online");
        }
        finally { gate.TrySetResult(true); await client.CloseAsync(); }
        Check(completed && await request == null, "cancelled request must not wait for its send");
    }

    private static async Task CancelQueuedSend()
    {
        var server = new Server { HoldBusiness = true };
        var gate = SendGate();
        server.BusinessSend = gate.Task;
        using var client = server.Client();
        Check(await client.StartAsync(), "login");
        var active = client.RequestAsync("echo");
        await Until(() => server.Business.Count == 1);
        using var cancellation = new CancellationTokenSource();
        var queued = client.RequestAsync("echo", cancellation: cancellation.Token);
        bool completed;
        try
        {
            cancellation.Cancel();
            completed = await Task.WhenAny(queued, Task.Delay(300)) == queued;
            Check(client.Online && !active.IsCompleted, "cancelling queued waiting does not cancel another request");
        }
        finally { gate.TrySetResult(true); await client.CloseAsync(); }
        Check(completed && await queued == null, "cancelled queued request must not wait for the send gate");
    }

    private static async Task ReplyBeforeSendContinuation()
    {
        var server = new Server();
        var gate = SendGate();
        server.BusinessSend = gate.Task;
        using var client = server.Client();
        Check(await client.StartAsync(), "login");
        var request = client.RequestAsync("echo");
        bool completed;
        try
        {
            completed = await Task.WhenAny(request, Task.Delay(300)) == request;
        }
        finally { gate.TrySetResult(true); await client.CloseAsync(); }
        Check(completed && (await request).Integer("ok") == 1,
            "decoded reply must not wait for a delayed send continuation");
    }

    private static async Task TimeoutActiveSend()
    {
        var server = new Server { HoldLoginReply = true };
        var gate = SendGate();
        server.LoginSend = gate.Task;
        using var client = server.Client(reconnectDelay: TimeSpan.FromSeconds(30));
        var starting = client.StartAsync();
        bool completed;
        try
        {
            completed = await Task.WhenAny(starting, Task.Delay(500)) == starting;
        }
        finally { gate.TrySetResult(true); await client.CloseAsync(); }
        Check(completed && !await starting, "handshake timeout must not wait for its send");
    }
}
