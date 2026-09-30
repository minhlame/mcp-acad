// =============================================================================
//  Json.cs: hand-rolled serialization / parsing
// =============================================================================
//  Copied from the Navisworks MCP bridge so the add-in has no NuGet runtime
//  dependencies that could conflict with assemblies AutoCAD already loads.
//  Parses objects with string/number/bool/null/array/object values (numbers
//  become double); serializes primitives, dictionaries, sequences and
//  anonymous types, skipping null members.
// =============================================================================

using System;
using System.Collections.Generic;
using System.Globalization;
using System.Text;

namespace AcadMcpBridge
{
    internal static class Json
    {
        // ── Serialize ───────────────────────────────────────────────────────

        public static string Serialize(object value)
        {
            var sb = new StringBuilder();
            WriteValue(sb, value);
            return sb.ToString();
        }

        private static void WriteValue(StringBuilder sb, object v)
        {
            if (v == null) { sb.Append("null"); return; }

            switch (v)
            {
                case string s: WriteString(sb, s); return;
                case bool b: sb.Append(b ? "true" : "false"); return;
                case int i: sb.Append(i.ToString(CultureInfo.InvariantCulture)); return;
                case long l: sb.Append(l.ToString(CultureInfo.InvariantCulture)); return;
                case double d: sb.Append(FormatDouble(d)); return;
                case float f: sb.Append(FormatDouble(f)); return;
                case decimal m: sb.Append(m.ToString(CultureInfo.InvariantCulture)); return;
                case Enum e: WriteString(sb, e.ToString()); return;
            }

            // Generic dictionary (e.g. Dictionary<string, object>)
            if (v is System.Collections.IDictionary dict)
            {
                WriteDict(sb, dict);
                return;
            }
            // Any IEnumerable (List<>, arrays, IEnumerable<>, etc.)
            if (v is System.Collections.IEnumerable seq)
            {
                WriteSeq(sb, seq);
                return;
            }
            // Anonymous types and POCOs: reflect over public properties.
            WriteObject(sb, v);
        }

        private static string FormatDouble(double d)
        {
            // R round-trips, but emits "Infinity"/"NaN" which aren't valid JSON.
            // Replace those with null-ish values to keep responses parseable.
            if (double.IsNaN(d) || double.IsInfinity(d)) return "null";
            string s = d.ToString("R", CultureInfo.InvariantCulture);
            // ensure decimal point so 1 vs 1.0 distinction is preserved... actually
            // JSON doesn't care, leave as-is.
            return s;
        }

        private static void WriteString(StringBuilder sb, string s)
        {
            sb.Append('"');
            foreach (char c in s)
            {
                switch (c)
                {
                    case '"': sb.Append("\\\""); break;
                    case '\\': sb.Append("\\\\"); break;
                    case '\b': sb.Append("\\b"); break;
                    case '\f': sb.Append("\\f"); break;
                    case '\n': sb.Append("\\n"); break;
                    case '\r': sb.Append("\\r"); break;
                    case '\t': sb.Append("\\t"); break;
                    default:
                        if (c < 0x20) sb.AppendFormat(CultureInfo.InvariantCulture, "\\u{0:x4}", (int)c);
                        else sb.Append(c);
                        break;
                }
            }
            sb.Append('"');
        }

        private static void WriteDict(StringBuilder sb, System.Collections.IDictionary dict)
        {
            sb.Append('{');
            bool first = true;
            foreach (System.Collections.DictionaryEntry kv in dict)
            {
                if (kv.Value == null) continue;       // mimic ignore-null behavior
                if (!first) sb.Append(',');
                first = false;
                WriteString(sb, kv.Key?.ToString() ?? "");
                sb.Append(':');
                WriteValue(sb, kv.Value);
            }
            sb.Append('}');
        }

        private static void WriteSeq(StringBuilder sb, System.Collections.IEnumerable seq)
        {
            sb.Append('[');
            bool first = true;
            foreach (object item in seq)
            {
                if (!first) sb.Append(',');
                first = false;
                WriteValue(sb, item);
            }
            sb.Append(']');
        }

        private static void WriteObject(StringBuilder sb, object obj)
        {
            sb.Append('{');
            bool first = true;
            var props = obj.GetType().GetProperties(
                System.Reflection.BindingFlags.Public | System.Reflection.BindingFlags.Instance);
            foreach (var p in props)
            {
                object val;
                try { val = p.GetValue(obj); }
                catch { continue; }
                if (val == null) continue;            // mimic ignore-null behavior

                if (!first) sb.Append(',');
                first = false;
                WriteString(sb, p.Name);
                sb.Append(':');
                WriteValue(sb, val);
            }
            sb.Append('}');
        }

        // ── Parse ───────────────────────────────────────────────────────────

        public static Dictionary<string, object> ParseObject(string text)
        {
            int i = 0;
            object root = ReadValue(text, ref i);
            return root as Dictionary<string, object> ?? new Dictionary<string, object>();
        }

        private static object ReadValue(string s, ref int i)
        {
            SkipWs(s, ref i);
            if (i >= s.Length) return null;

            char c = s[i];
            if (c == '{') return ReadObj(s, ref i);
            if (c == '[') return ReadArr(s, ref i);
            if (c == '"') return ReadStr(s, ref i);
            if (c == 't' || c == 'f') return ReadBool(s, ref i);
            if (c == 'n') { i = Math.Min(i + 4, s.Length); return null; }
            return ReadNum(s, ref i);
        }

        private static Dictionary<string, object> ReadObj(string s, ref int i)
        {
            var d = new Dictionary<string, object>();
            i++; // skip '{'
            SkipWs(s, ref i);
            if (i < s.Length && s[i] == '}') { i++; return d; }

            while (i < s.Length)
            {
                SkipWs(s, ref i);
                if (i >= s.Length || s[i] != '"') break;
                string key = ReadStr(s, ref i);
                SkipWs(s, ref i);
                if (i < s.Length && s[i] == ':') i++;
                object val = ReadValue(s, ref i);
                d[key] = val;
                SkipWs(s, ref i);
                if (i < s.Length && s[i] == ',') { i++; continue; }
                if (i < s.Length && s[i] == '}') { i++; break; }
                break;
            }
            return d;
        }

        private static List<object> ReadArr(string s, ref int i)
        {
            var list = new List<object>();
            i++; // skip '['
            SkipWs(s, ref i);
            if (i < s.Length && s[i] == ']') { i++; return list; }

            while (i < s.Length)
            {
                list.Add(ReadValue(s, ref i));
                SkipWs(s, ref i);
                if (i < s.Length && s[i] == ',') { i++; continue; }
                if (i < s.Length && s[i] == ']') { i++; break; }
                break;
            }
            return list;
        }

        private static string ReadStr(string s, ref int i)
        {
            var sb = new StringBuilder();
            i++; // opening "
            while (i < s.Length && s[i] != '"')
            {
                if (s[i] == '\\' && i + 1 < s.Length)
                {
                    char esc = s[i + 1];
                    switch (esc)
                    {
                        case '"': sb.Append('"'); i += 2; break;
                        case '\\': sb.Append('\\'); i += 2; break;
                        case '/': sb.Append('/'); i += 2; break;
                        case 'b': sb.Append('\b'); i += 2; break;
                        case 'f': sb.Append('\f'); i += 2; break;
                        case 'n': sb.Append('\n'); i += 2; break;
                        case 'r': sb.Append('\r'); i += 2; break;
                        case 't': sb.Append('\t'); i += 2; break;
                        case 'u':
                            if (i + 5 < s.Length)
                            {
                                int code = Convert.ToInt32(s.Substring(i + 2, 4), 16);
                                sb.Append((char)code);
                                i += 6;
                            }
                            else { i += 2; }
                            break;
                        default: sb.Append(esc); i += 2; break;
                    }
                }
                else
                {
                    sb.Append(s[i++]);
                }
            }
            if (i < s.Length) i++; // closing "
            return sb.ToString();
        }

        private static bool ReadBool(string s, ref int i)
        {
            if (s[i] == 't') { i = Math.Min(i + 4, s.Length); return true; }
            i = Math.Min(i + 5, s.Length); return false;
        }

        private static object ReadNum(string s, ref int i)
        {
            int start = i;
            while (i < s.Length && (char.IsDigit(s[i]) || "+-.eE".IndexOf(s[i]) >= 0)) i++;
            string token = s.Substring(start, i - start);
            if (double.TryParse(token, NumberStyles.Float, CultureInfo.InvariantCulture, out double d))
                return d;
            return 0.0;
        }

        private static void SkipWs(string s, ref int i)
        {
            while (i < s.Length && char.IsWhiteSpace(s[i])) i++;
        }
    }
}
