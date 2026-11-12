using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;

namespace Skyext.Client
{
    // Small, reflection-free JSON boundary; integer literals remain Int64.
    public static class Json
    {
        public static object Parse(string text)
        {
            var parser = new Parser(text);
            var value = parser.Value(0);
            parser.Space();
            if (!parser.End)
            {
                throw new InvalidDataException("Trailing JSON");
            }

            return value;
        }
        public static string Stringify(object value)
        {
            var output = new StringBuilder();
            Write(output, value, 0);
            return output.ToString();
        }
        private static void Write(StringBuilder b, object value, int depth)
        {
            if (depth > 64)
            {
                throw new InvalidDataException("JSON nesting exceeds 64");
            }

            if (value == null)
            {
                b.Append("null");
                return;
            }
            if (value is string text)
            {
                b.Append('"');
                foreach (char c in text)
                {
                    if (c == '"' || c == '\\')
                    {
                        b.Append('\\').Append(c);
                    }
                    else if (c < 32)
                    {
                        b.Append("\\u").Append(((int)c).ToString("x4"));
                    }
                    else
                    {
                        b.Append(c);
                    }
                }

                b.Append('"');
                return;
            }
            if (value is bool flag)
            {
                b.Append(flag ? "true" : "false");
                return;
            }
            if (value is IDictionary map)
            {
                b.Append('{');
                bool first = true;
                foreach (DictionaryEntry pair in map)
                {
                    if (!(pair.Key is string))
                    {
                        throw new InvalidDataException("JSON object keys must be strings");
                    }

                    if (!first)
                    {
                        b.Append(',');
                    }

                    first = false;
                    Write(b, pair.Key, depth + 1);
                    b.Append(':');
                    Write(b, pair.Value, depth + 1);
                }
                b.Append('}');
                return;
            }
            if (value is IEnumerable list)
            {
                b.Append('[');
                bool first = true;
                foreach (var item in list)
                {
                    if (!first)
                    {
                        b.Append(',');
                    }

                    first = false;
                    Write(b, item, depth + 1);
                }
                b.Append(']');
                return;
            }
            if (value is byte || value is sbyte || value is short || value is ushort || value is int || value is uint || value is long || value is ulong || value is decimal)
            {
                b.Append(Convert.ToString(value, CultureInfo.InvariantCulture));
                return;
            }
            if (value is float || value is double)
            {
                double n = Convert.ToDouble(value);
                if (double.IsInfinity(n) || double.IsNaN(n))
                {
                    throw new InvalidDataException("Invalid JSON number");
                }

                b.Append(n.ToString("R", CultureInfo.InvariantCulture));
                return;
            }
            throw new InvalidDataException("Unsupported JSON value");
        }
        private sealed class Parser
        {
            private readonly string text; private int p;
            public Parser(string text)
            {
                this.text = text ?? throw new ArgumentNullException(nameof(text));
            }
            public bool End => p == text.Length;
            public void Space()
            {
                while (!End && (text[p] == ' ' || text[p] == '\t' || text[p] == '\n' || text[p] == '\r'))
                {
                    ++p;
                }
            }
            private char Take()
            {
                if (End)
                {
                    throw new InvalidDataException("Truncated JSON");
                }

                return text[p++];
            }
            public object Value(int depth)
            {
                if (depth > 64)
                {
                    throw new InvalidDataException("JSON nesting exceeds 64");
                }

                Space();
                char c = Take();
                if (c == '"')
                {
                    return String();
                }

                if (c == '{')
                {
                    var map = new Dictionary<string, object>();
                    Space();
                    if (!End && text[p] == '}')
                    {
                        ++p;
                        return map;
                    }
                    while (true)
                    {
                        Space();
                        if (Take() != '"')
                        {
                            throw new InvalidDataException("Expected JSON key");
                        }

                        string key = String();
                        Space();
                        if (Take() != ':')
                        {
                            throw new InvalidDataException("Expected colon");
                        }

                        map.Add(key, Value(depth + 1));
                        Space();
                        char next = Take();
                        if (next == '}')
                        {
                            return map;
                        }

                        if (next != ',')
                        {
                            throw new InvalidDataException("Expected comma");
                        }
                    }
                }
                if (c == '[')
                {
                    var list = new List<object>();
                    Space();
                    if (!End && text[p] == ']')
                    {
                        ++p;
                        return list;
                    }
                    while (true)
                    {
                        list.Add(Value(depth + 1));
                        Space();
                        char next = Take();
                        if (next == ']')
                        {
                            return list;
                        }

                        if (next != ',')
                        {
                            throw new InvalidDataException("Expected comma");
                        }
                    }
                }
                foreach (var literal in new[] { "true", "false", "null" })
                {
                    if (c == literal[0])
                    {
                        for (int i = 1; i < literal.Length; i++)
                        {
                            if (Take() != literal[i])
                            {
                                throw new InvalidDataException("Invalid JSON literal");
                            }
                        }

                        return literal == "null" ? null : (object)(literal == "true");
                    }
                }

                int start = p - 1;
                while (!End && "0123456789+-.eE".IndexOf(text[p]) >= 0)
                {
                    ++p;
                }

                string token = text.Substring(start, p - start);
                // Reject leading zeros, missing fractional digits and malformed exponents.
                if (!System.Text.RegularExpressions.Regex.IsMatch(token, @"^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$"))
                {
                    throw new InvalidDataException("Invalid JSON number");
                }

                if (token.IndexOfAny(new[] { '.', 'e', 'E' }) < 0)
                {
                    if (!long.TryParse(token, NumberStyles.Integer, CultureInfo.InvariantCulture, out var integer))
                    {
                        throw new InvalidDataException("JSON integer exceeds Int64");
                    }

                    return integer;
                }
                double number = double.Parse(token, CultureInfo.InvariantCulture);
                if (double.IsInfinity(number) || double.IsNaN(number))
                {
                    throw new InvalidDataException("Invalid JSON number");
                }

                return number;
            }
            private string String()
            {
                var b = new StringBuilder();
                while (true)
                {
                    char c = Take();
                    if (c == '"')
                    {
                        return b.ToString();
                    }

                    if (c < 32)
                    {
                        throw new InvalidDataException("Control character in JSON string");
                    }

                    if (c != '\\')
                    {
                        b.Append(c);
                        continue;
                    }
                    c = Take();
                    if (c == 'u')
                    {
                        int n = 0;
                        for (int i = 0; i < 4; i++)
                        {
                            int h = "0123456789abcdef".IndexOf(char.ToLowerInvariant(Take()));
                            if (h < 0)
                            {
                                throw new InvalidDataException("Invalid Unicode escape");
                            }

                            n = n * 16 + h;
                        }
                        b.Append((char)n);
                    }
                    else
                    {
                        int i = "\"\\/bfnrt".IndexOf(c);
                        if (i < 0)
                        {
                            throw new InvalidDataException("Invalid JSON escape");
                        }

                        b.Append("\"\\/\b\f\n\r\t"[i]);
                    }
                }
            }
        }
    }
}
