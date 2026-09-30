// Compiles sample snippets with SnippetCompiler against the AutoCAD API of the
// generation matching the current runtime. Exit code 0 = all checks passed.

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;

namespace AcadMcpBridge
{
    internal static class Program
    {
        private static int Main()
        {
            string runtime = RuntimeInformation.FrameworkDescription;
            string apiVersion = runtime.StartsWith(".NET Framework") ? "24.0.0"
                : Environment.Version.Major == 8 ? "25.0.0"
                : "26.0.0";

            string nuget = Environment.GetEnvironmentVariable("NUGET_PACKAGES")
                           ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".nuget", "packages");
            var api = new[] { ("autocad.net", "acmgd.dll"), ("autocad.net.core", "accoremgd.dll"), ("autocad.net.model", "acdbmgd.dll") }
                .Select(p => Directory.GetFiles(Path.Combine(nuget, p.Item1, apiVersion, "lib"), p.Item2, SearchOption.AllDirectories).Single())
                .ToList();

            Console.WriteLine($"{runtime}  AutoCAD API {apiVersion}  csc: {Environment.GetEnvironmentVariable("AUTOCAD_MCP_CSC") ?? "(next to assembly)"}");

            int failures = 0;
            void Check(string name, string code, Func<SnippetCompiler.Result, bool> ok)
            {
                var r = SnippetCompiler.Compile(code, new List<string>(), api);
                bool pass = ok(r);
                if (!pass) failures++;
                string errors = string.Join("; ", r.Errors.Select(e => e is IDictionary<string, object> d
                    ? $"{d["id"]} line {(d.TryGetValue("line", out var l) ? l : "?")}: {d["message"]}" : e.ToString()));
                Console.WriteLine($"  {(pass ? "PASS" : "FAIL")}  {name}  [{r.CompilerLabel}]{(errors.Length > 0 ? "  " + errors : "")}");
            }

            Check("AutoCAD types, LINQ, modern C#", @"
var ms = (BlockTableRecord)transaction.GetObject(SymbolUtilityServices.GetBlockModelSpaceId(database), OpenMode.ForRead);
var p = new Point3d(1, 2, 3);
string label = $""{p.X:0.0}"" + (document?.Name ?? """");
editor.WriteMessage(label);
return ms.Cast<ObjectId>().GroupBy(id => id.ObjectClass.DxfName).Select(g => new { type = g.Key, count = g.Count() });",
                r => r.Success && r.Assembly != null);

            Check("Exception and Application aliases", @"
try { return Application.DocumentManager.Count; }
catch (Exception ex) { return ex.Message; }",
                r => r.Success);

            Check("compile error reports the snippet line", @"
var x = 1;
return undefinedName;",
                r => !r.Success && r.Errors.OfType<IDictionary<string, object>>()
                         .Any(d => (string)d["id"] == "CS0103" && d.TryGetValue("line", out var l) && (int)l == 3));

            Console.WriteLine(failures == 0 ? "  all checks passed" : $"  {failures} check(s) failed");
            return failures == 0 ? 0 : 1;
        }
    }
}
