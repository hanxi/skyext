using System;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;

namespace Skyext.Client
{
    // Reads the standard binary schema produced by `skyext generate proto`.
    // No reflection, dynamic code generation or Unity dependency is required.
    public sealed class SprotoCodec : IProtocolCodec
    {
        private sealed class Field
        {
            public string Name;
            public int Tag, Kind, Type, Extra, Key = -1;
            public bool Array, Map;
        }
        private sealed class Schema
        {
            public string Name;
            public List<Field> Fields = new List<Field>();
        }
        private sealed class Protocol
        {
            public string Name;
            public int Tag, Request = -1, Response = -1;
        }
        private sealed class Raw
        {
            public long Number;
            public byte[] Bytes;
        }
        private readonly List<Schema> types = new List<Schema>();
        private readonly Dictionary<string, Protocol> names = new Dictionary<string, Protocol>();
        private readonly Dictionary<int, Protocol> tags = new Dictionary<int, Protocol>();
        private readonly Dictionary<long, int> responses = new Dictionary<long, int>();
        private readonly Schema package;
        public string Checksum
        {
            get;
        }

        public SprotoCodec(byte[] spb, string packageName = "base.package")
        {
            using (var md5 = MD5.Create())
            {
                Checksum = BitConverter.ToString(md5.ComputeHash(spb)).Replace("-", "").ToLowerInvariant();
            }

            var root = ReadRaw(spb, 0, out _);
            foreach (var bytes in Elements(root[0].Bytes))
            {
                var raw = ReadRaw(bytes, 0, out _);
                var schema = new Schema { Name = Encoding.UTF8.GetString(raw[0].Bytes) };
                if (raw.TryGetValue(1, out var fields))
                {
                    foreach (var item in Elements(fields.Bytes))
                    {
                        var f = ReadRaw(item, 0, out _);
                        schema.Fields.Add(new Field
                        {
                            Name = Encoding.UTF8.GetString(f[0].Bytes),
                            Tag = (int)f[3].Number,
                            Kind = f.ContainsKey(1) ? (int)f[1].Number : 4,
                            Type = f.ContainsKey(2) ? (int)f[2].Number : -1,
                            Extra = f.ContainsKey(1) && f.ContainsKey(2) ? (int)f[2].Number : 0,
                            Array = f.ContainsKey(4) && f[4].Number != 0,
                            Key = f.ContainsKey(5) ? (int)f[5].Number : -1,
                            Map = f.ContainsKey(6) && f[6].Number != 0,
                        });
                    }
                }

                types.Add(schema);
            }
            if (root.TryGetValue(1, out var protocols))
            {
                foreach (var bytes in Elements(protocols.Bytes))
                {
                    var raw = ReadRaw(bytes, 0, out _);
                    var p = new Protocol
                    {
                        Name = Encoding.UTF8.GetString(raw[0].Bytes),
                        Tag = (int)raw[1].Number,
                        Request = raw.ContainsKey(2) ? (int)raw[2].Number : -1,
                        Response = raw.ContainsKey(3) ? (int)raw[3].Number : -1,
                    };
                    names.Add(p.Name, p);
                    tags.Add(p.Tag, p);
                }
            }

            package = types.Single(t => t.Name == packageName);
        }

        public byte[] EncodeRequest(string name, IDictionary<string, object> body, long session)
        {
            if (!names.TryGetValue(name, out var p))
            {
                throw new ArgumentException("Unknown protocol: " + name);
            }

            if (session <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(session));
            }

            var header = Encode(package, new Dictionary<string, object> { ["type"] = (long)p.Tag, ["session"] = session }, 0);
            var data = p.Request < 0 ? Array.Empty<byte>() : Encode(types[p.Request], body, 0);
            if (p.Response >= 0)
            {
                responses[session] = p.Response;
            }

            return Pack(Concat(header, data));
        }

        public Packet Decode(byte[] bytes)
        {
            var unpacked = Unpack(bytes);
            var raw = ReadRaw(unpacked, 0, out var used);
            var header = Decode(package, raw, 0);
            var session = header.Integer("session");
            if (header.TryGetValue("type", out var tag))
            {
                var p = tags[Convert.ToInt32(tag)];
                return new Packet
                {
                    IsRequest = true,
                    Name = p.Name,
                    Session = session,
                    Body = p.Request < 0 ? new Dictionary<string, object>() : Decode(types[p.Request], ReadRaw(unpacked, used, out _), 0),
                };
            }
            if (session <= 0)
            {
                throw new InvalidDataException("Response has no session");
            }

            Dictionary<string, object> body = null;
            if (responses.TryGetValue(session, out var type))
            {
                body = Decode(types[type], ReadRaw(unpacked, used, out _), 0);
                responses.Remove(session);
            }
            return new Packet { Session = session, Body = body };
        }

        public void ForgetResponse(long session) => responses.Remove(session);

        private static Dictionary<int, Raw> ReadRaw(byte[] bytes, int offset, out int used)
        {
            int start = offset, count = U16(bytes, offset), tag = -1;
            int body = checked(offset + 2 + count * 2);
            Need(bytes, body, 0);
            var result = new Dictionary<int, Raw>();
            for (int i = 0; i < count; i++)
            {
                int v = U16(bytes, offset + 2 + i * 2);
                if ((v & 1) != 0)
                {
                    tag += (v + 1) / 2;
                    continue;
                }
                ++tag;
                if (v != 0)
                {
                    result.Add(tag, new Raw { Number = v / 2 - 1 });
                }
                else
                {
                    int length = I32(bytes, body);
                    body = checked(body + 4);
                    Need(bytes, body, length);
                    var data = new byte[length];
                    Buffer.BlockCopy(bytes, body, data, 0, length);
                    body += length;
                    result.Add(tag, new Raw { Bytes = data });
                }
            }
            used = body - start;
            return result;
        }

        private Dictionary<string, object> Decode(Schema schema, Dictionary<int, Raw> raw, int depth)
        {
            if (depth > 64)
            {
                throw new InvalidDataException("sproto nesting exceeds 64");
            }

            var result = new Dictionary<string, object>();
            foreach (var field in schema.Fields)
            {
                if (!raw.TryGetValue(field.Tag, out var r))
                {
                    continue;
                }

                if (!field.Array)
                {
                    result[field.Name] = DecodeOne(field, r, depth + 1);
                    continue;
                }
                var data = r.Bytes ?? throw new InvalidDataException("Invalid array");
                var list = new List<object>();
                if (field.Kind == 0 || field.Kind == 3)
                {
                    if (data.Length > 0)
                    {
                        int width = data[0];
                        if ((width != 4 && width != 8) || (data.Length - 1) % width != 0)
                        {
                            throw new InvalidDataException("Invalid numeric array");
                        }

                        for (int i = 1; i < data.Length; i += width)
                        {
                            list.Add(DecodeOne(field, new Raw { Bytes = Slice(data, i, width) }, depth + 1));
                        }
                    }
                }
                else if (field.Kind == 1)
                {
                    foreach (byte b in data)
                    {
                        list.Add(b != 0);
                    }
                }
                else
                {
                    foreach (var item in Elements(data))
                    {
                        list.Add(DecodeOne(field, new Raw { Bytes = item }, depth + 1));
                    }
                }

                if (field.Key < 0)
                {
                    result[field.Name] = list;
                }
                else
                {
                    var map = new Dictionary<object, object>();
                    var sub = types[field.Type];
                    string keyName = sub.Fields.Single(f => f.Tag == field.Key).Name;
                    foreach (Dictionary<string, object> item in list)
                    {
                        map[item[keyName]] = field.Map ? item[sub.Fields.Single(f => f.Tag != field.Key).Name] : item;
                    }

                    result[field.Name] = map;
                }
            }
            return result;
        }

        private object DecodeOne(Field f, Raw raw, int depth)
        {
            if (f.Kind == 0)
            {
                long v = raw.Bytes == null ? raw.Number : raw.Bytes.Length == 4 ? I32(raw.Bytes, 0)
                    : raw.Bytes.Length == 8 ? BitConverter.ToInt64(Little(raw.Bytes), 0) : throw new InvalidDataException("Invalid int64");
                return f.Extra == 0 ? (object)v : v / Math.Pow(10, f.Extra);
            }
            if (f.Kind == 1)
            {
                return raw.Bytes == null && raw.Number != 0;
            }

            if (f.Kind == 2)
            {
                return f.Extra == 1 ? (object)raw.Bytes : Encoding.UTF8.GetString(raw.Bytes);
            }

            if (f.Kind == 3)
            {
                if (raw.Bytes == null || raw.Bytes.Length != 8)
                {
                    throw new InvalidDataException("Invalid double");
                }

                return BitConverter.ToDouble(Little(raw.Bytes), 0);
            }
            return Decode(types[f.Type], ReadRaw(raw.Bytes, 0, out _), depth);
        }

        private byte[] Encode(Schema schema, IDictionary<string, object> body, int depth)
        {
            if (depth > 64)
            {
                throw new InvalidDataException("sproto nesting exceeds 64");
            }

            var headers = new List<ushort>();
            using (var data = new MemoryStream())
            {
                int previous = -1;
                foreach (var f in schema.Fields.OrderBy(f => f.Tag))
                {
                    if (body == null || !body.TryGetValue(f.Name, out var v) || v == null)
                    {
                        continue;
                    }

                    int skip = f.Tag - previous - 1;
                    while (skip > 0)
                    {
                        int n = Math.Min(skip, 32768);
                        headers.Add((ushort)(n * 2 - 1));
                        skip -= n;
                    }
                    previous = f.Tag;
                    long integer = 0;
                    bool scalar = !f.Array && (f.Kind == 0 || f.Kind == 1);
                    if (scalar)
                    {
                        integer = f.Kind == 1 ? (Convert.ToBoolean(v) ? 1 : 0)
                        : f.Extra == 0 ? Convert.ToInt64(v) : checked((long)Math.Round(Convert.ToDouble(v) * Math.Pow(10, f.Extra), MidpointRounding.AwayFromZero));
                    }

                    if (scalar && integer >= 0 && integer < 32767)
                    {
                        headers.Add((ushort)((integer + 1) * 2));
                    }
                    else
                    {
                        headers.Add(0);
                        var payload = f.Array ? EncodeArray(f, v, depth + 1) : EncodeOne(f, v, depth + 1);
                        Write32(data, payload.Length);
                        data.Write(payload, 0, payload.Length);
                    }
                }
                using (var result = new MemoryStream())
                {
                    Write16(result, checked((ushort)headers.Count));
                    foreach (var h in headers)
                    {
                        Write16(result, h);
                    }

                    data.Position = 0;
                    data.CopyTo(result);
                    return result.ToArray();
                }
            }
        }

        private byte[] EncodeArray(Field f, object value, int depth)
        {
            var items = new List<object>();
            if (f.Key >= 0 && value is IDictionary map)
            {
                var sub = types[f.Type];
                string key = sub.Fields.Single(x => x.Tag == f.Key).Name;
                foreach (DictionaryEntry pair in map)
                {
                    if (f.Map)
                    {
                        items.Add(new Dictionary<string, object> { [key] = pair.Key, [sub.Fields.Single(x => x.Tag != f.Key).Name] = pair.Value });
                    }
                    else
                    {
                        var item = new Dictionary<string, object>((IDictionary<string, object>)pair.Value) { [key] = pair.Key };
                        items.Add(item);
                    }
                }
            }
            else
            {
                foreach (var item in (IEnumerable)value)
                {
                    items.Add(item);
                }
            }

            using (var output = new MemoryStream())
            {
                if (f.Kind == 0 || f.Kind == 3)
                {
                    if (items.Count == 0)
                    {
                        return output.ToArray();
                    }

                    var encoded = items.Select(x => EncodeOne(f, x, depth)).ToList();
                    int width = f.Kind == 3 || encoded.Any(x => x.Length == 8) ? 8 : 4;
                    output.WriteByte((byte)width);
                    foreach (var bytes in encoded)
                    {
                        var full = bytes.Length == width ? bytes : Little(BitConverter.GetBytes((long)I32(bytes, 0)));
                        output.Write(full, 0, full.Length);
                    }
                }
                else
                {
                    foreach (var item in items)
                    {
                        if (f.Kind == 1)
                        {
                            output.WriteByte(Convert.ToBoolean(item) ? (byte)1 : (byte)0);
                            continue;
                        }
                        var bytes = EncodeOne(f, item, depth);
                        Write32(output, bytes.Length);
                        output.Write(bytes, 0, bytes.Length);
                    }
                }

                return output.ToArray();
            }
        }

        private byte[] EncodeOne(Field f, object value, int depth)
        {
            if (f.Kind == 0)
            {
                long n = f.Extra == 0 ? Convert.ToInt64(value) : checked((long)Math.Round(Convert.ToDouble(value) * Math.Pow(10, f.Extra), MidpointRounding.AwayFromZero));
                return n >= int.MinValue && n <= int.MaxValue ? Little(BitConverter.GetBytes((int)n)) : Little(BitConverter.GetBytes(n));
            }
            if (f.Kind == 2)
            {
                return f.Extra == 1 ? (byte[])value : Encoding.UTF8.GetBytes((string)value);
            }

            if (f.Kind == 3)
            {
                return Little(BitConverter.GetBytes(Convert.ToDouble(value)));
            }

            return Encode(types[f.Type], (IDictionary<string, object>)value, depth);
        }

        private static IEnumerable<byte[]> Elements(byte[] bytes)
        {
            int p = 0;
            while (p < bytes.Length)
            {
                int length = I32(bytes, p);
                p += 4;
                yield return Slice(bytes, p, length);
                p = checked(p + length);
            }
        }
        private static void Need(byte[] bytes, int offset, int length)
        {
            if (offset < 0 || length < 0 || offset > bytes.Length - length)
            {
                throw new InvalidDataException("Truncated sproto");
            }
        }
        private static int U16(byte[] bytes, int p)
        {
            Need(bytes, p, 2);
            return bytes[p] | bytes[p + 1] << 8;
        }
        private static int I32(byte[] bytes, int p)
        {
            Need(bytes, p, 4);
            return bytes[p] | bytes[p + 1] << 8 | bytes[p + 2] << 16 | bytes[p + 3] << 24;
        }
        private static byte[] Slice(byte[] bytes, int p, int length)
        {
            Need(bytes, p, length);
            var copy = new byte[length];
            Buffer.BlockCopy(bytes, p, copy, 0, length);
            return copy;
        }
        private static byte[] Little(byte[] bytes)
        {
            if (!BitConverter.IsLittleEndian)
            {
                Array.Reverse(bytes);
            }

            return bytes;
        }
        private static void Write16(Stream stream, ushort n)
        {
            stream.WriteByte((byte)n);
            stream.WriteByte((byte)(n >> 8));
        }
        private static void Write32(Stream stream, int n)
        {
            for (int i = 0; i < 4; i++)
            {
                stream.WriteByte((byte)(n >> (i * 8)));
            }
        }
        private static byte[] Concat(byte[] a, byte[] b)
        {
            var data = new byte[checked(a.Length + b.Length)];
            Buffer.BlockCopy(a, 0, data, 0, a.Length);
            Buffer.BlockCopy(b, 0, data, a.Length, b.Length);
            return data;
        }

        public static byte[] Pack(byte[] bytes)
        {
            using (var output = new MemoryStream())
            {
                int runHeader = -1, runCount = 0;
                for (int p = 0; p < bytes.Length; p += 8)
                {
                    var block = new byte[8];
                    Buffer.BlockCopy(bytes, p, block, 0, Math.Min(8, bytes.Length - p));
                    int mask = 0, count = 0;
                    for (int i = 0; i < 8; i++)
                    {
                        if (block[i] != 0)
                        {
                            mask |= 1 << i;
                            ++count;
                        }
                    }

                    if (mask == 255 || (runCount > 0 && count >= 6))
                    {
                        if (runCount == 0)
                        {
                            output.WriteByte(255);
                            runHeader = (int)output.Position;
                            output.WriteByte(0);
                        }
                        output.Write(block, 0, 8);
                        ++runCount;
                        long end = output.Position;
                        output.Position = runHeader;
                        output.WriteByte((byte)(runCount - 1));
                        output.Position = end;
                        if (runCount == 256)
                        {
                            runCount = 0;
                        }
                    }
                    else
                    {
                        runCount = 0;
                        output.WriteByte((byte)mask);
                        for (int i = 0; i < 8; i++)
                        {
                            if (block[i] != 0)
                            {
                                output.WriteByte(block[i]);
                            }
                        }
                    }
                }
                return output.ToArray();
            }
        }

        public static byte[] Unpack(byte[] bytes)
        {
            using (var output = new MemoryStream())
            {
                int p = 0;
                while (p < bytes.Length)
                {
                    int mask = bytes[p++];
                    if (mask == 255)
                    {
                        Need(bytes, p, 1);
                        int length = (bytes[p++] + 1) * 8;
                        Need(bytes, p, length);
                        output.Write(bytes, p, length);
                        p += length;
                    }
                    else
                    {
                        for (int i = 0; i < 8; i++)
                        {
                            if ((mask & (1 << i)) == 0)
                            {
                                output.WriteByte(0);
                            }
                            else
                            {
                                Need(bytes, p, 1);
                                output.WriteByte(bytes[p++]);
                            }
                        }
                    }

                    if (output.Length > 1024 * 1024)
                    {
                        throw new InvalidDataException("Unpacked packet exceeds 1 MiB");
                    }
                }
                return output.ToArray();
            }
        }
    }
}
