using System;
using System.IO;
using System.Threading;
using System.Threading.Tasks;

internal static class TestTasks
{
    internal static async Task WaitAsync(Task operation, TimeSpan timeout)
    {
        using var timer = new CancellationTokenSource();
        if (await Task.WhenAny(operation, Task.Delay(timeout, timer.Token)) != operation)
            throw new TimeoutException("Test operation timed out");
        timer.Cancel();
        await operation;
    }
    internal static async Task<T> WaitAsync<T>(Task<T> operation, TimeSpan timeout)
    {
        await WaitAsync((Task)operation, timeout);
        return await operation;
    }
    internal static async Task ReadExactlyAsync(Stream stream, byte[] bytes)
    {
        int offset = 0;
        while (offset < bytes.Length)
        {
            int size = await stream.ReadAsync(bytes, offset, bytes.Length - offset);
            if (size == 0)
                throw new EndOfStreamException();
            offset += size;
        }
    }
}
