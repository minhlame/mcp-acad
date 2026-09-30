// =============================================================================
//  SnippetCompiler.cs: wrap and compile a C# snippet with an external csc
// =============================================================================
//  No AutoCAD types are used here, so the compile path can be exercised
//  outside AutoCAD (addin/tests/CompileCheck) on every target framework.
//
//  Compilation is OUT OF PROCESS, so no compiler assemblies are loaded into
//  AutoCAD:
//
//    1. AUTOCAD_MCP_CSC, if set.
//    2. roslyn\csc.exe next to AcadMcpBridge.dll (or one folder up, shared by
//       the per-framework folders of the installed bundle), copied by the csproj
//       from Microsoft.Net.Compilers.Toolset. It runs on .NET Framework, which
//       every Windows has, and can compile against .NET Framework or .NET 8+.
//    3. .NET Framework only: the csc.exe that ships with .NET Framework 4.8
//       (C# 5 only).
//
//  References are every assembly the host process has loaded, plus the
//  framework: the fixed list below on .NET Framework, and the runtime's
//  trusted platform assemblies on .NET 8+ (which has no single mscorlib).
// =============================================================================

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;

namespace AcadMcpBridge
{
    internal static class SnippetCompiler
    {
        internal const string SnippetNamespace = "McpGeneratedCode";
        internal const string SnippetClass = "CodeExecutor";
        private const int CompileTimeoutMs = 60000;

        // Usings available to every snippet. System.Drawing / System.Windows.Forms
        // are referenced but not imported: their Color / Application would clash.
        private static readonly string[] DefaultUsings =
        {
            "System",
            "System.Collections.Generic",
            "System.IO",
            "System.Linq",
            "System.Text",
            "Autodesk.AutoCAD.ApplicationServices",
            "Autodesk.AutoCAD.Colors",
            "Autodesk.AutoCAD.DatabaseServices",
            "Autodesk.AutoCAD.EditorInput",
            "Autodesk.AutoCAD.Geometry",
            "Autodesk.AutoCAD.Runtime",
            // Autodesk.AutoCAD.Runtime.Exception would otherwise make `Exception` ambiguous.
            "Exception = System.Exception",
            "Application = Autodesk.AutoCAD.ApplicationServices.Application",
        };

        private static readonly string[] NetFrameworkReferences =
        {
            "mscorlib.dll", "System.dll", "System.Core.dll", "System.Data.dll",
            "System.Drawing.dll", "System.Windows.Forms.dll", "System.Xml.dll",
            "System.Xml.Linq.dll", "Microsoft.CSharp.dll", "netstandard.dll",
        };

        private static readonly Regex MetadataErrorRx = new Regex(
            @"error CS0009: Metadata file '(?<path>[^']+)'", RegexOptions.Compiled);

        private static readonly Regex DiagnosticRx = new Regex(
            @"^(?:(?<file>.*?)\((?<line>\d+),(?<col>\d+)\)\s*:\s*)?(?<sev>error|warning)\s+(?<id>CS\d+)\s*:\s*(?<msg>.*)$",
            RegexOptions.Compiled);

        private static readonly bool IsNetFramework =
            RuntimeInformation.FrameworkDescription.StartsWith(".NET Framework", StringComparison.OrdinalIgnoreCase);

        // Framework assemblies never change while the process runs; reading their
        // identities costs tens of milliseconds, so it is done once.
        private static readonly Lazy<List<KeyValuePair<AssemblyName, string>>> PlatformAssemblies =
            new Lazy<List<KeyValuePair<AssemblyName, string>>>(ReadPlatformAssemblies);

        internal sealed class Result
        {
            public bool Success;
            public Assembly Assembly;
            public string CompilerLabel;
            public bool ModernCompiler;
            public List<object> Errors = new List<object>();
            public List<object> Warnings = new List<object>();
        }

        /// <param name="extraReferences">Assemblies to reference that the process
        /// has not loaded (used by the compile check outside AutoCAD).</param>
        public static Result Compile(string code, IEnumerable<string> extraUsings,
                                     IEnumerable<string> extraReferences = null)
        {
            string csc = LocateCompiler(out string label, out bool modern);
            var result = new Result { CompilerLabel = label, ModernCompiler = modern };

            string work = Path.Combine(Path.GetTempPath(), "autocad_mcp_code", Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(work);
            try
            {
                string source = Path.Combine(work, "snippet.cs");
                string dll = Path.Combine(work, "snippet.dll");
                File.WriteAllText(source, WrapSource(code, extraUsings), new UTF8Encoding(false));

                var references = CollectReferences(extraReferences);
                string stdout = null;
                for (int attempt = 0; attempt < 3; attempt++)
                {
                    string rsp = Path.Combine(work, "csc.rsp");
                    File.WriteAllLines(rsp, BuildArguments(source, dll, references, modern), new UTF8Encoding(false));

                    int exit = RunCompiler(csc, rsp, work, out stdout);
                    if (exit == 0 && File.Exists(dll))
                    {
                        result.Success = true;
                        break;
                    }

                    // A loaded assembly csc cannot read as a reference (CS0009) is dropped
                    // and the compile retried, rather than failing the user's snippet.
                    var unreadable = MetadataErrorRx.Matches(stdout).Cast<Match>()
                        .Select(m => m.Groups["path"].Value).ToList();
                    if (unreadable.Count == 0) break;
                    references.RemoveAll(r => unreadable.Any(x => string.Equals(x, r, StringComparison.OrdinalIgnoreCase)));
                }

                ParseDiagnostics(stdout ?? "", result);
                if (result.Success)
                    result.Assembly = Assembly.Load(File.ReadAllBytes(dll));
                else if (result.Errors.Count == 0)
                    result.Errors.Add(new { message = (stdout ?? "").Trim() });
                return result;
            }
            finally
            {
                try { Directory.Delete(work, true); } catch { /* temp dir, best effort */ }
            }
        }

        private static string WrapSource(string code, IEnumerable<string> extraUsings)
        {
            var sb = new StringBuilder();
            foreach (string u in DefaultUsings.Concat(extraUsings ?? Enumerable.Empty<string>()).Distinct())
                sb.Append("using ").Append(u).Append(";\r\n");
            sb.Append("\r\nnamespace ").Append(SnippetNamespace).Append("\r\n{\r\n");
            sb.Append("    public static class ").Append(SnippetClass).Append("\r\n    {\r\n");
            sb.Append("        public static object Execute(Document document, Database database, Editor editor,\r\n");
            sb.Append("                                     Transaction transaction, object[] parameters)\r\n        {\r\n");
            sb.Append("#line 1 \"snippet\"\r\n");
            sb.Append(code).Append("\r\n");
            sb.Append("#line hidden\r\n");
            // Makes `return` optional; unreachable when the snippet already returns.
            sb.Append("            return null;\r\n");
            sb.Append("        }\r\n    }\r\n}\r\n");
            return sb.ToString();
        }

        private static IEnumerable<string> BuildArguments(string source, string dll, List<string> references, bool modern)
        {
            yield return "/nostdlib+";
            yield return "/nologo";
            yield return "/target:library";
            yield return "/platform:x64";
            yield return "/optimize-";
            yield return "/debug-";
            yield return "/utf8output";
            // 1701/1702: binding-redirect assumptions between loaded versions; 162: the
            // wrapper's trailing `return null;`.
            yield return "/nowarn:1701,1702,162";
            if (modern) yield return "/langversion:latest";
            yield return Quote("/out:" + dll);
            foreach (string r in references) yield return Quote("/reference:" + r);
            yield return Quote(source);
        }

        private static string Quote(string arg) => "\"" + arg + "\"";

        private static int RunCompiler(string csc, string rsp, string workDir, out string output)
        {
            // /noconfig only takes effect on the command line, not inside the .rsp (CS2023).
            var psi = new ProcessStartInfo(csc, "/noconfig @\"" + rsp + "\"")
            {
                WorkingDirectory = workDir,
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                StandardOutputEncoding = Encoding.UTF8,
            };

            using (Process proc = Process.Start(psi))
            {
                var stderrTask = proc.StandardError.ReadToEndAsync();
                var stdoutTask = proc.StandardOutput.ReadToEndAsync();
                if (!proc.WaitForExit(CompileTimeoutMs))
                {
                    try { proc.Kill(); } catch { }
                    throw new TimeoutException($"csc did not finish within {CompileTimeoutMs / 1000} s");
                }
                output = stdoutTask.Result + stderrTask.Result;
                return proc.ExitCode;
            }
        }

        private static void ParseDiagnostics(string output, Result result)
        {
            foreach (string raw in output.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries))
            {
                Match m = DiagnosticRx.Match(raw.Trim());
                if (!m.Success) continue;

                // Positions inside the user's code are reported against "snippet" (via #line);
                // anything else is in the wrapper and has no useful line number.
                bool inSnippet = m.Groups["file"].Value.EndsWith("snippet", StringComparison.OrdinalIgnoreCase);
                var diag = new Dictionary<string, object>
                {
                    ["id"] = m.Groups["id"].Value,
                    ["message"] = m.Groups["msg"].Value,
                };
                if (inSnippet && m.Groups["line"].Success)
                {
                    diag["line"] = int.Parse(m.Groups["line"].Value);
                    diag["column"] = int.Parse(m.Groups["col"].Value);
                }

                if (m.Groups["sev"].Value == "error") result.Errors.Add(diag);
                else result.Warnings.Add(diag);
            }
        }

        private static string LocateCompiler(out string label, out bool modern)
        {
            string over = Environment.GetEnvironmentVariable("AUTOCAD_MCP_CSC");
            if (!string.IsNullOrEmpty(over) && File.Exists(over))
            {
                label = "custom: " + over;
                modern = !over.StartsWith(RuntimeDirectory(), StringComparison.OrdinalIgnoreCase);
                return over;
            }

            // Beside the DLL in a build folder; one level up in the installed bundle,
            // where Contents\roslyn\ is shared by the per-framework folders.
            string addinDir = Path.GetDirectoryName(typeof(SnippetCompiler).Assembly.Location) ?? "";
            string roslyn = new[] { Path.Combine(addinDir, "roslyn", "csc.exe"),
                                    Path.Combine(addinDir, "..", "roslyn", "csc.exe") }
                .Select(Path.GetFullPath).FirstOrDefault(File.Exists)
                ?? Path.Combine(addinDir, "roslyn", "csc.exe");
            if (File.Exists(roslyn))
            {
                string version = "";
                try { version = " " + FileVersionInfo.GetVersionInfo(roslyn).ProductVersion?.Split('+')[0]; } catch { }
                label = "roslyn" + version;
                modern = true;
                return roslyn;
            }

            // The .NET Framework compiler cannot target .NET 8+, so it is no fallback there.
            string framework = Path.Combine(RuntimeDirectory(), "csc.exe");
            if (IsNetFramework && File.Exists(framework))
            {
                label = "framework csc (C# 5)";
                modern = false;
                return framework;
            }

            throw new FileNotFoundException(
                "No C# compiler found. Expected " + roslyn + " (reinstall the add-in).");
        }

        private static string RuntimeDirectory() => RuntimeEnvironment.GetRuntimeDirectory();

        // One reference per simple name (highest version wins; duplicates are a CS1703 error).
        private static List<string> CollectReferences(IEnumerable<string> extraReferences)
        {
            var byName = new Dictionary<string, KeyValuePair<Version, string>>(StringComparer.OrdinalIgnoreCase);

            void Add(string name, Version version, string path)
            {
                if (!byName.TryGetValue(name, out var existing) || existing.Key < version)
                    byName[name] = new KeyValuePair<Version, string>(version, path);
            }

            foreach (var platform in PlatformAssemblies.Value)
                Add(platform.Key.Name, platform.Key.Version ?? new Version(0, 0), platform.Value);

            foreach (Assembly a in AppDomain.CurrentDomain.GetAssemblies())
            {
                if (a.IsDynamic) continue;
                string location;
                try { location = a.Location; } catch { continue; }
                if (string.IsNullOrEmpty(location) || !File.Exists(location)) continue;

                AssemblyName an = a.GetName();
                if (an.Name.StartsWith(SnippetNamespace)) continue;
                Add(an.Name, an.Version ?? new Version(0, 0), location);
            }

            foreach (string path in extraReferences ?? Enumerable.Empty<string>())
            {
                AssemblyName an = TryGetAssemblyName(path);
                if (an != null) Add(an.Name, an.Version ?? new Version(0, 0), path);
            }

            return byName.Values.Select(v => v.Value).ToList();
        }

        private static List<KeyValuePair<AssemblyName, string>> ReadPlatformAssemblies()
        {
            IEnumerable<string> paths;
            if (IsNetFramework)
            {
                // Version 0.0 so a loaded copy of the same assembly takes precedence.
                return NetFrameworkReferences
                    .Select(f => Path.Combine(RuntimeDirectory(), f))
                    .Where(File.Exists)
                    .Select(p => new KeyValuePair<AssemblyName, string>(
                        new AssemblyName(Path.GetFileNameWithoutExtension(p)) { Version = new Version(0, 0) }, p))
                    .ToList();
            }

            // Set by the .NET host; when a native host leaves it empty, fall back to
            // the shared-framework folder the runtime was loaded from.
            string tpa = AppContext.GetData("TRUSTED_PLATFORM_ASSEMBLIES") as string;
            paths = !string.IsNullOrEmpty(tpa)
                ? tpa.Split(new[] { Path.PathSeparator }, StringSplitOptions.RemoveEmptyEntries)
                : Directory.GetFiles(RuntimeDirectory(), "*.dll");

            var list = new List<KeyValuePair<AssemblyName, string>>();
            foreach (string path in paths)
            {
                AssemblyName an = TryGetAssemblyName(path);
                if (an != null) list.Add(new KeyValuePair<AssemblyName, string>(an, path));
            }
            return list;
        }

        // Null for native DLLs and anything else that is not a managed assembly.
        private static AssemblyName TryGetAssemblyName(string path)
        {
            try { return AssemblyName.GetAssemblyName(path); }
            catch { return null; }
        }
    }
}
