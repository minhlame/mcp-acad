// =============================================================================
//  CodeRunner.cs: /code/execute, compile and run C# inside AutoCAD
// =============================================================================
//  The AutoCAD counterpart of send_code_to_revit / send_code_to_navisworks.
//  The caller sends the BODY of a method; it is wrapped as
//
//      public static object Execute(Document document, Database database,
//                                   Editor editor, Transaction transaction,
//                                   object[] parameters)
//
//  compiled to an in-memory assembly and invoked on the AutoCAD main thread
//  with the active document locked and `transaction` already started. The
//  transaction commits when the snippet returns and aborts if it throws (or
//  when dry_run is set), so a failed run leaves the drawing untouched. The
//  return value is converted to JSON before the commit, while DBObjects are
//  still open.
//
//  Compilation is in SnippetCompiler.cs.
//
//  Each call loads one small assembly into the default load context, which
//  cannot be unloaded; restart AutoCAD after thousands of calls.
// =============================================================================

using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text;

using Autodesk.AutoCAD.ApplicationServices;
using Autodesk.AutoCAD.DatabaseServices;
using Autodesk.AutoCAD.EditorInput;
using Autodesk.AutoCAD.Geometry;

using AcApp = Autodesk.AutoCAD.ApplicationServices.Application;
using Exception = System.Exception;

namespace AcadMcpBridge
{
    internal static class CodeRunner
    {
        private const int MaxOutputChars = 100000;
        private const int MaxSequenceItems = 1000;
        private const int MaxDepth = 8;

        // ─────────────────────────────────────────────────────────────────────
        //  Entry point: called on the HTTP worker thread
        // ─────────────────────────────────────────────────────────────────────

        public static object Execute(Dictionary<string, object> body, Func<Func<object>, object> runOnUi)
        {
            string code = body.TryGetValue("code", out object c) ? c as string : null;
            if (string.IsNullOrWhiteSpace(code))
                throw new ArgumentException(
                    "'code' is required: the body of Execute(Document document, Database database, " +
                    "Editor editor, Transaction transaction, object[] parameters)");

            object[] parameters = body.TryGetValue("parameters", out object p) && p is IList list
                ? list.Cast<object>().ToArray()
                : new object[0];

            bool dryRun = body.TryGetValue("dry_run", out object d) && d is bool db && db;

            var extraUsings = new List<string>();
            if (body.TryGetValue("usings", out object u) && u is IList ul)
            {
                foreach (object o in ul)
                {
                    string s = (o as string)?.Trim().TrimEnd(';');
                    if (!string.IsNullOrEmpty(s)) extraUsings.Add(s.StartsWith("using ") ? s.Substring(6).Trim() : s);
                }
            }

            var compileWatch = Stopwatch.StartNew();
            SnippetCompiler.Result compiled = SnippetCompiler.Compile(code, extraUsings);
            compileWatch.Stop();

            if (!compiled.Success)
            {
                return new
                {
                    success = false,
                    stage = "compile",
                    compiler = compiled.CompilerLabel,
                    errors = compiled.Errors,
                    warnings = compiled.Warnings.Count > 0 ? compiled.Warnings : null,
                    compile_ms = compileWatch.ElapsedMilliseconds,
                    hint = !compiled.ModernCompiler
                        ? "Compiled with the .NET Framework csc (C# 5 only): avoid $\"...\", ?., => members, " +
                          "tuples and pattern matching, or reinstall the add-in so roslyn\\csc.exe is present."
                        : null,
                };
            }

            MethodInfo entry = compiled.Assembly
                .GetType(SnippetCompiler.SnippetNamespace + "." + SnippetCompiler.SnippetClass)
                .GetMethod("Execute", BindingFlags.Public | BindingFlags.Static);

            return runOnUi(() => Invoke(entry, parameters, dryRun, compiled, compileWatch.ElapsedMilliseconds));
        }

        private static object Invoke(MethodInfo entry, object[] parameters, bool dryRun,
                                     SnippetCompiler.Result compiled, long compileMs)
        {
            Document doc = AcApp.DocumentManager.MdiActiveDocument;
            if (doc == null)
                throw new InvalidOperationException("No drawing is open in AutoCAD.");
            if (!doc.Editor.IsQuiescent)
                throw new InvalidOperationException(
                    "AutoCAD is busy running a command. Press Esc in AutoCAD and try again.");

            var output = new StringWriter();
            TextWriter originalOut = Console.Out;
            var watch = Stopwatch.StartNew();

            object converted = null;
            string resultType = null;
            Exception failure = null;
            bool committed = false;

            Console.SetOut(output);
            try
            {
                using (doc.LockDocument())
                using (Transaction tr = doc.TransactionManager.StartTransaction())
                {
                    object result = entry.Invoke(null, new object[] { doc, doc.Database, doc.Editor, tr, parameters });
                    resultType = DescribeType(result?.GetType());
                    try { converted = ToJsonSafe(result, 0, new HashSet<object>(ReferenceEqualityComparer.Instance)); }
                    catch (Exception ex) { converted = "<result could not be converted: " + ex.Message + ">"; }

                    if (!dryRun)
                    {
                        tr.Commit();
                        committed = true;
                    }
                    // Disposing an uncommitted transaction aborts it.
                }
                if (committed) doc.Editor.UpdateScreen();
            }
            catch (TargetInvocationException tie) { failure = tie.InnerException ?? tie; }
            catch (Exception ex) { failure = ex; }
            finally
            {
                Console.SetOut(originalOut);
                watch.Stop();
            }

            string printed = output.ToString();
            if (printed.Length > MaxOutputChars)
                printed = printed.Substring(0, MaxOutputChars) + "\n... [output truncated]";

            if (failure != null)
            {
                BridgePlugin.Log($"x /code/execute runtime: {failure.GetType().Name}: {failure.Message}");
                return new
                {
                    success = false,
                    stage = "runtime",
                    compiler = compiled.CompilerLabel,
                    error = failure.GetType().FullName,
                    detail = failure.Message,
                    stack_trace = SnippetStackTrace(failure),
                    output = printed.Length > 0 ? printed : null,
                    rolled_back = !committed,
                    compile_ms = compileMs,
                    execute_ms = watch.ElapsedMilliseconds,
                };
            }

            return new
            {
                success = true,
                compiler = compiled.CompilerLabel,
                result = converted,
                result_type = resultType,
                output = printed.Length > 0 ? printed : null,
                committed,
                warnings = compiled.Warnings.Count > 0 ? compiled.Warnings : null,
                compile_ms = compileMs,
                execute_ms = watch.ElapsedMilliseconds,
            };
        }

        // ─────────────────────────────────────────────────────────────────────
        //  Result conversion
        // ─────────────────────────────────────────────────────────────────────
        //  Convert to plain dictionaries/lists: primitives, geometry values and
        //  anonymous/snippet-defined types pass through, collections are capped,
        //  and database objects are summarised by type, handle and layer.
        //  DBObjects are checked before IEnumerable because BlockTableRecord and
        //  the symbol tables enumerate every ObjectId they own.

        private static object ToJsonSafe(object v, int depth, HashSet<object> seen)
        {
            if (v == null) return null;
            switch (v)
            {
                case string _:
                case bool _:
                case Enum _:
                    return v;
                case int _: case long _: case double _: case float _: case decimal _:
                    return v;
                case short s: return (int)s;
                case byte b: return (int)b;
                case uint ui: return (long)ui;
                case ulong ul: return (double)ul;
                case char ch: return ch.ToString();
                case Guid g: return g.ToString();
                case DateTime dt: return dt.ToString("o");
                case TimeSpan ts: return ts.ToString();

                case Point3d p3: return new[] { p3.X, p3.Y, p3.Z };
                case Point2d p2: return new[] { p2.X, p2.Y };
                case Vector3d v3: return new[] { v3.X, v3.Y, v3.Z };
                case Vector2d v2: return new[] { v2.X, v2.Y };
                case Extents3d e:
                    return new Dictionary<string, object>
                    {
                        ["min"] = new[] { e.MinPoint.X, e.MinPoint.Y, e.MinPoint.Z },
                        ["max"] = new[] { e.MaxPoint.X, e.MaxPoint.Y, e.MaxPoint.Z },
                    };
                case Handle h: return h.ToString();
                case ObjectId id: return SummariseId(id);
                case SelectedObject so: return SummariseId(so.ObjectId);
                case DBObject dbo: return SummariseDbObject(dbo);
            }

            if (depth >= MaxDepth) return Summarise(v);

            Type type = v.GetType();
            if (!type.IsValueType)
            {
                if (seen.Contains(v)) return "<cycle: " + type.Name + ">";
                seen.Add(v);
            }
            try
            {
                if (v is IDictionary dict)
                {
                    var outDict = new Dictionary<string, object>();
                    foreach (DictionaryEntry kv in dict)
                        outDict[kv.Key?.ToString() ?? ""] = ToJsonSafe(kv.Value, depth + 1, seen);
                    return outDict;
                }

                // Before IsPlainData: LINQ / yield iterators are compiler-generated too.
                if (v is IEnumerable seq)
                {
                    var items = new List<object>();
                    int total = 0;
                    foreach (object item in seq)
                    {
                        if (total++ < MaxSequenceItems) items.Add(ToJsonSafe(item, depth + 1, seen));
                    }
                    if (total > MaxSequenceItems)
                        items.Add($"... {total - MaxSequenceItems} more item(s) truncated ({total} total)");
                    return items;
                }

                if (IsPlainData(type))
                {
                    var outObj = new Dictionary<string, object>();
                    foreach (PropertyInfo p in type.GetProperties(BindingFlags.Public | BindingFlags.Instance))
                    {
                        if (p.GetIndexParameters().Length > 0) continue;
                        object val;
                        try { val = p.GetValue(v); } catch { continue; }
                        outObj[p.Name] = ToJsonSafe(val, depth + 1, seen);
                    }
                    foreach (FieldInfo f in type.GetFields(BindingFlags.Public | BindingFlags.Instance))
                        outObj[f.Name] = ToJsonSafe(f.GetValue(v), depth + 1, seen);
                    return outObj;
                }

                return Summarise(v);
            }
            finally
            {
                if (!type.IsValueType) seen.Remove(v);
            }
        }

        // Anonymous types, tuples and types the snippet declared itself.
        private static bool IsPlainData(Type type)
        {
            if (type.IsDefined(typeof(CompilerGeneratedAttribute), false)) return true;
            if (type.FullName != null && type.FullName.StartsWith("System.ValueTuple")) return true;
            if (type.FullName != null && type.FullName.StartsWith("System.Tuple")) return true;
            return type.Assembly.GetName().Name.StartsWith(SnippetCompiler.SnippetNamespace);
        }

        // Anonymous and generic type names spell out every type argument with its
        // assembly identity, which can run to kilobytes; the short form is enough.
        private static string DescribeType(Type type)
        {
            if (type == null) return null;
            if (IsPlainData(type)) return "anonymous object";
            return type.IsGenericType ? type.GetGenericTypeDefinition().FullName : type.FullName;
        }

        private static object SummariseId(ObjectId id)
        {
            if (id.IsNull) return null;
            var summary = new Dictionary<string, object> { ["handle"] = id.Handle.ToString() };
            try { summary["class"] = id.ObjectClass?.DxfName; } catch { }
            if (id.IsErased) summary["erased"] = true;
            return summary;
        }

        private static object SummariseDbObject(DBObject o)
        {
            var summary = new Dictionary<string, object> { ["type"] = o.GetType().Name };
            try { summary["handle"] = o.Handle.ToString(); } catch { }
            try
            {
                if (o is Entity ent) summary["layer"] = ent.Layer;
                if (o is SymbolTableRecord rec) summary["name"] = rec.Name;
            }
            catch { /* object closed or erased */ }
            return summary;
        }

        private static object Summarise(object v)
        {
            var summary = new Dictionary<string, object> { ["type"] = v.GetType().FullName };
            PropertyInfo name = v.GetType().GetProperty("Name", BindingFlags.Public | BindingFlags.Instance);
            if (name != null && name.PropertyType == typeof(string))
            {
                try { summary["name"] = name.GetValue(v); } catch { }
            }
            string text = null;
            try { text = v.ToString(); } catch { }
            if (text != null && text != v.GetType().FullName) summary["text"] = text;
            return summary;
        }

        // First frame of the reflection call on .NET Framework and on .NET 8+.
        private static readonly string[] ReflectionFrames =
        {
            "   at System.RuntimeMethodHandle.InvokeMethod",
            "   at InvokeStub_",
            "   at System.Reflection.MethodBaseInvoker",
        };

        // Stack frames up to (not including) our reflection call, so the caller sees
        // the snippet's own frames rather than the bridge's plumbing.
        private static string SnippetStackTrace(Exception ex)
        {
            string trace = ex.StackTrace ?? "";
            int cut = ReflectionFrames.Select(f => trace.IndexOf(f, StringComparison.Ordinal))
                                      .Where(i => i > 0).DefaultIfEmpty(-1).Min();
            return (cut > 0 ? trace.Substring(0, cut) : trace).TrimEnd();
        }

        private sealed class ReferenceEqualityComparer : IEqualityComparer<object>
        {
            public static readonly ReferenceEqualityComparer Instance = new ReferenceEqualityComparer();
            public new bool Equals(object x, object y) => ReferenceEquals(x, y);
            public int GetHashCode(object obj) => RuntimeHelpers.GetHashCode(obj);
        }
    }
}
