using System;
using System.Collections.Generic;

namespace Skyext.Client
{
    public sealed class Packet
    {
        public string Name
        {
            get; set;
        }
        public long Session
        {
            get; set;
        }
        public bool IsRequest
        {
            get; set;
        }
        public Dictionary<string, object> Body
        {
            get; set;
        }
    }

    // Implementations are called under the session lock and need no internal synchronization.
    public interface IProtocolCodec
    {
        string Checksum
        {
            get;
        }
        byte[] EncodeRequest(string name, IDictionary<string, object> body, long session);
        Packet Decode(byte[] bytes);
        void ForgetResponse(long session);
    }

    public static class Fields
    {
        public static long Integer(this IDictionary<string, object> data, string key, long fallback = 0)
            => data != null && data.TryGetValue(key, out var v) ? Convert.ToInt64(v) : fallback;

        public static string Text(this IDictionary<string, object> data, string key)
            => data != null && data.TryGetValue(key, out var v) ? v as string : null;

        public static byte[] Bytes(this IDictionary<string, object> data, string key)
            => data != null && data.TryGetValue(key, out var v) ? v as byte[] : null;
    }
}
