// Generated. Do not edit.
using System.Collections.Generic;
namespace Skyext.Generated
{
    public sealed class T_child
    {
        public long? @id { get; set; }
        public string @name { get; set; }
        public Dictionary<string, object> ToWire()
        {
            var data = new Dictionary<string, object>();
            if (this.@id != null)
            {
                data["id"] = this.@id.Value;
            }
            if (this.@name != null)
            {
                data["name"] = this.@name;
            }
            return data;
        }
        public static T_child FromWire(IDictionary<string, object> data)
        {
            if (data == null) return null;
            var result = new T_child();
            if (data.TryGetValue("id", out var v_id) && v_id != null)
            {
                result.@id = (long)v_id;
            }
            if (data.TryGetValue("name", out var v_name) && v_name != null)
            {
                result.@name = (string)v_name;
            }
            return result;
        }
    }
    public sealed class T_entry
    {
        public string @key { get; set; }
        public long? @value { get; set; }
        public Dictionary<string, object> ToWire()
        {
            var data = new Dictionary<string, object>();
            if (this.@key != null)
            {
                data["key"] = this.@key;
            }
            if (this.@value != null)
            {
                data["value"] = this.@value.Value;
            }
            return data;
        }
        public static T_entry FromWire(IDictionary<string, object> data)
        {
            if (data == null) return null;
            var result = new T_entry();
            if (data.TryGetValue("key", out var v_key) && v_key != null)
            {
                result.@key = (string)v_key;
            }
            if (data.TryGetValue("value", out var v_value) && v_value != null)
            {
                result.@value = (long)v_value;
            }
            return result;
        }
    }
    public sealed class T_package
    {
        public long? @type { get; set; }
        public long? @session { get; set; }
        public Dictionary<string, object> ToWire()
        {
            var data = new Dictionary<string, object>();
            if (this.@type != null)
            {
                data["type"] = this.@type.Value;
            }
            if (this.@session != null)
            {
                data["session"] = this.@session.Value;
            }
            return data;
        }
        public static T_package FromWire(IDictionary<string, object> data)
        {
            if (data == null) return null;
            var result = new T_package();
            if (data.TryGetValue("type", out var v_type) && v_type != null)
            {
                result.@type = (long)v_type;
            }
            if (data.TryGetValue("session", out var v_session) && v_session != null)
            {
                result.@session = (long)v_session;
            }
            return result;
        }
    }
    public sealed class T_payload
    {
        public long? @id { get; set; }
        public string @text { get; set; }
        public byte[] @raw { get; set; }
        public bool? @enabled { get; set; }
        public List<long> @integers { get; set; }
        public List<string> @names { get; set; }
        public T_child @nested { get; set; }
        public Dictionary<long, T_child> @children { get; set; }
        public List<double> @doubles { get; set; }
        public List<bool> @flags { get; set; }
        public double? @fixed { get; set; }
        public Dictionary<string, long> @values { get; set; }
        public Dictionary<string, object> ToWire()
        {
            var data = new Dictionary<string, object>();
            if (this.@id != null)
            {
                data["id"] = this.@id.Value;
            }
            if (this.@text != null)
            {
                data["text"] = this.@text;
            }
            if (this.@raw != null)
            {
                data["raw"] = this.@raw;
            }
            if (this.@enabled != null)
            {
                data["enabled"] = this.@enabled.Value;
            }
            if (this.@integers != null)
            {
                var items = new List<object>();
                foreach (var item in this.@integers)
                {
                    items.Add(item);
                }
                data["integers"] = items;
            }
            if (this.@names != null)
            {
                var items = new List<object>();
                foreach (var item in this.@names)
                {
                    items.Add(item);
                }
                data["names"] = items;
            }
            if (this.@nested != null)
            {
                data["nested"] = this.@nested.ToWire();
            }
            if (this.@children != null)
            {
                var items = new Dictionary<object, object>();
                foreach (var item in this.@children)
                {
                    items.Add(item.Key, item.Value.ToWire());
                }
                data["children"] = items;
            }
            if (this.@doubles != null)
            {
                var items = new List<object>();
                foreach (var item in this.@doubles)
                {
                    items.Add(item);
                }
                data["doubles"] = items;
            }
            if (this.@flags != null)
            {
                var items = new List<object>();
                foreach (var item in this.@flags)
                {
                    items.Add(item);
                }
                data["flags"] = items;
            }
            if (this.@fixed != null)
            {
                data["fixed"] = this.@fixed.Value;
            }
            if (this.@values != null)
            {
                var items = new Dictionary<object, object>();
                foreach (var item in this.@values)
                {
                    items.Add(item.Key, item.Value);
                }
                data["values"] = items;
            }
            return data;
        }
        public static T_payload FromWire(IDictionary<string, object> data)
        {
            if (data == null) return null;
            var result = new T_payload();
            if (data.TryGetValue("id", out var v_id) && v_id != null)
            {
                result.@id = (long)v_id;
            }
            if (data.TryGetValue("text", out var v_text) && v_text != null)
            {
                result.@text = (string)v_text;
            }
            if (data.TryGetValue("raw", out var v_raw) && v_raw != null)
            {
                result.@raw = (byte[])v_raw;
            }
            if (data.TryGetValue("enabled", out var v_enabled) && v_enabled != null)
            {
                result.@enabled = (bool)v_enabled;
            }
            if (data.TryGetValue("integers", out var v_integers) && v_integers != null)
            {
                result.@integers = new List<long>();
                foreach (var item in (IEnumerable<object>)v_integers)
                {
                    result.@integers.Add((long)item);
                }
            }
            if (data.TryGetValue("names", out var v_names) && v_names != null)
            {
                result.@names = new List<string>();
                foreach (var item in (IEnumerable<object>)v_names)
                {
                    result.@names.Add((string)item);
                }
            }
            if (data.TryGetValue("nested", out var v_nested) && v_nested != null)
            {
                result.@nested = T_child.FromWire((IDictionary<string, object>)v_nested);
            }
            if (data.TryGetValue("children", out var v_children) && v_children != null)
            {
                result.@children = new Dictionary<long, T_child>();
                foreach (var item in (IDictionary<object, object>)v_children)
                {
                    result.@children.Add((long)item.Key, T_child.FromWire((IDictionary<string, object>)item.Value));
                }
            }
            if (data.TryGetValue("doubles", out var v_doubles) && v_doubles != null)
            {
                result.@doubles = new List<double>();
                foreach (var item in (IEnumerable<object>)v_doubles)
                {
                    result.@doubles.Add((double)item);
                }
            }
            if (data.TryGetValue("flags", out var v_flags) && v_flags != null)
            {
                result.@flags = new List<bool>();
                foreach (var item in (IEnumerable<object>)v_flags)
                {
                    result.@flags.Add((bool)item);
                }
            }
            if (data.TryGetValue("fixed", out var v_fixed) && v_fixed != null)
            {
                result.@fixed = (double)v_fixed;
            }
            if (data.TryGetValue("values", out var v_values) && v_values != null)
            {
                result.@values = new Dictionary<string, long>();
                foreach (var item in (IDictionary<object, object>)v_values)
                {
                    result.@values.Add((string)item.Key, (long)item.Value);
                }
            }
            return result;
        }
    }
    public static class ProtocolNames
    {
        public const string P_echo = "echo";
        public const string P_notice = "notice";
    }
}
