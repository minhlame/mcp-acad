// =============================================================================
//  AutoCAD MCP Bridge: HTTP listener hosted inside full AutoCAD
// =============================================================================
//  Listens on http://localhost:8766/ (AUTOCAD_MCP_BRIDGE_PORT overrides) and
//  serves two routes to the Python MCP server:
//
//    GET/POST /health        bridge version, AutoCAD version, active drawing
//    POST     /code/execute  compile + run a C# snippet (see CodeRunner.cs)
//
//  Lifecycle
//  ─────────
//  The autoloader bundle loads the DLL at AutoCAD start-up; Initialize() runs
//  on the main thread, captures it, and starts the listener. The MCPBRIDGE
//  command prints status and restarts the listener if it stopped.
//
//  Threading
//  ─────────
//  HttpListener delivers requests on worker threads, but the AutoCAD API may
//  only be used from the main thread. RunOnUi() marshals onto it through a
//  hidden WinForms control created in Initialize(); the code then runs in the
//  application context, so CodeRunner locks the document itself.
//
//  Security
//  ────────
//  The listener binds to localhost only. Requests carrying an Origin header,
//  or POSTs that are not application/json, are refused: browsers add Origin
//  to cross-site requests and cannot send application/json to another origin
//  without a CORS preflight this listener never approves, so a web page the
//  user visits cannot reach /code/execute.
//
//  Log: %TEMP%\autocad_mcp_bridge.log
// =============================================================================

using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Text;
using System.Threading;
using System.Windows.Forms;

using Autodesk.AutoCAD.Runtime;

using AcApp = Autodesk.AutoCAD.ApplicationServices.Application;
using Exception = System.Exception;

[assembly: ExtensionApplication(typeof(AcadMcpBridge.BridgePlugin))]
[assembly: CommandClass(typeof(AcadMcpBridge.BridgePlugin))]

namespace AcadMcpBridge
{
    public class BridgePlugin : IExtensionApplication
    {
        internal const string Version = "1.1.0";
        private const int DefaultPort = 8766;
        private static readonly TimeSpan UiTimeout = TimeSpan.FromMinutes(5);

        private static readonly string LogPath =
            Path.Combine(Path.GetTempPath(), "autocad_mcp_bridge.log");

        private static readonly object StartLock = new object();
        private static HttpListener _listener;
        private static Control _uiInvoker;
        private static int _port = DefaultPort;

        // ─────────────────────────────────────────────────────────────────────
        //  IExtensionApplication
        // ─────────────────────────────────────────────────────────────────────

        public void Initialize()
        {
            try
            {
                // Created on the main thread; forcing the handle binds it there.
                _uiInvoker = new Control();
                IntPtr unused = _uiInvoker.Handle;

                string env = Environment.GetEnvironmentVariable("AUTOCAD_MCP_BRIDGE_PORT");
                if (int.TryParse(env, out int p) && p > 0 && p < 65536) _port = p;

                TryStartListener();
            }
            catch (Exception ex)
            {
                Log("Initialize failed: " + ex);
            }
        }

        public void Terminate()
        {
            try { _listener?.Stop(); } catch { /* AutoCAD is shutting down */ }
        }

        [CommandMethod("MCPBRIDGE")]
        public static void StatusCommand()
        {
            TryStartListener();
            var ed = AcApp.DocumentManager.MdiActiveDocument?.Editor;
            bool listening = _listener != null && _listener.IsListening;
            ed?.WriteMessage(listening
                ? $"\nMCP Bridge {Version} listening on http://localhost:{_port}/"
                : $"\nMCP Bridge {Version} is NOT listening. See {LogPath}");
        }

        // ─────────────────────────────────────────────────────────────────────
        //  HTTP listener
        // ─────────────────────────────────────────────────────────────────────

        private static void TryStartListener()
        {
            lock (StartLock)
            {
                if (_listener != null && _listener.IsListening) return;
                try
                {
                    _listener = new HttpListener();
                    _listener.Prefixes.Add($"http://localhost:{_port}/");
                    _listener.Start();
                    new Thread(ListenLoop) { IsBackground = true, Name = "AcadMcpBridge-HttpListener" }.Start();
                    Log($"Listener started on http://localhost:{_port}/");
                }
                catch (Exception ex)
                {
                    Log("Listener failed to start: " + ex);
                    _listener = null;
                }
            }
        }

        private static void ListenLoop()
        {
            HttpListener listener = _listener;
            while (listener != null && listener.IsListening)
            {
                HttpListenerContext ctx;
                try { ctx = listener.GetContext(); }
                catch (HttpListenerException) { break; }
                catch (ObjectDisposedException) { break; }
                catch (Exception ex) { Log("GetContext error: " + ex); continue; }

                ThreadPool.QueueUserWorkItem(_ => HandleRequest(ctx));
            }
        }

        private static void HandleRequest(HttpListenerContext ctx)
        {
            string path = (ctx.Request.Url?.AbsolutePath ?? "/").TrimEnd('/').ToLowerInvariant();
            if (path.Length == 0) path = "/";

            try
            {
                string refusal = RefusalReason(ctx.Request);
                if (refusal != null)
                {
                    Log($"refused {ctx.Request.HttpMethod} {path}: {refusal}");
                    Respond(ctx, 403, new { error = "Forbidden", detail = refusal });
                    return;
                }

                Dictionary<string, object> body = ReadJsonBody(ctx.Request);
                Log($"-> {ctx.Request.HttpMethod} {path}");
                Respond(ctx, 200, Dispatch(path, body));
            }
            catch (Exception ex)
            {
                Log($"x {path}: {ex.GetType().Name}: {ex.Message}");
                try { Respond(ctx, 500, new { error = ex.GetType().Name, detail = ex.Message, path }); }
                catch { /* response already half-written */ }
            }
        }

        private static string RefusalReason(HttpListenerRequest req)
        {
            if (!string.IsNullOrEmpty(req.Headers["Origin"]))
                return "requests from web pages are not accepted";
            if (req.HttpMethod != "POST" && req.HttpMethod != "GET")
                return "only GET and POST are supported";
            if (req.HttpMethod == "POST" &&
                (req.ContentType == null || !req.ContentType.StartsWith("application/json", StringComparison.OrdinalIgnoreCase)))
                return "Content-Type must be application/json";
            return null;
        }

        private static object Dispatch(string path, Dictionary<string, object> body)
        {
            switch (path)
            {
                case "/health":
                    return RunOnUi(() =>
                    {
                        var doc = AcApp.DocumentManager.MdiActiveDocument;
                        return new
                        {
                            ok = true,
                            bridge_version = Version,
                            port = _port,
                            autocad_version = AcApp.Version.ToString(),
                            drawing = doc?.Name,
                            idle = doc?.Editor.IsQuiescent,
                        };
                    });

                case "/code/execute":
                    // Compiles on this worker thread; only the invocation goes to the main thread.
                    return CodeRunner.Execute(body, RunOnUi);

                default:
                    throw new InvalidOperationException($"unknown route: {path}");
            }
        }

        // ─────────────────────────────────────────────────────────────────────
        //  Main-thread marshaling
        // ─────────────────────────────────────────────────────────────────────

        internal static object RunOnUi(Func<object> func)
        {
            if (_uiInvoker == null || !_uiInvoker.IsHandleCreated)
                throw new InvalidOperationException(
                    "MCP Bridge was not initialized on the AutoCAD main thread. Run MCPBRIDGE in AutoCAD.");

            object result = null;
            Exception captured = null;
            IAsyncResult pending = _uiInvoker.BeginInvoke((MethodInvoker)(() =>
            {
                try { result = func(); }
                catch (Exception ex) { captured = ex; }
            }));

            if (!pending.AsyncWaitHandle.WaitOne(UiTimeout))
                throw new TimeoutException(
                    $"AutoCAD did not run the request within {UiTimeout.TotalMinutes:0} minutes; " +
                    "it may be showing a dialog. The request can still run once AutoCAD is free.");
            _uiInvoker.EndInvoke(pending);

            if (captured != null) throw new Exception(captured.Message, captured);
            return result;
        }

        // ─────────────────────────────────────────────────────────────────────
        //  HTTP I/O and logging
        // ─────────────────────────────────────────────────────────────────────

        private static Dictionary<string, object> ReadJsonBody(HttpListenerRequest req)
        {
            if (!req.HasEntityBody) return new Dictionary<string, object>();
            using (var sr = new StreamReader(req.InputStream, Encoding.UTF8))
            {
                string text = sr.ReadToEnd();
                return string.IsNullOrWhiteSpace(text) ? new Dictionary<string, object>() : Json.ParseObject(text);
            }
        }

        private static void Respond(HttpListenerContext ctx, int statusCode, object payload)
        {
            byte[] data = Encoding.UTF8.GetBytes(Json.Serialize(payload));
            ctx.Response.StatusCode = statusCode;
            ctx.Response.ContentType = "application/json; charset=utf-8";
            ctx.Response.ContentLength64 = data.Length;
            ctx.Response.OutputStream.Write(data, 0, data.Length);
            ctx.Response.OutputStream.Close();
        }

        internal static void Log(string message)
        {
            try { File.AppendAllText(LogPath, $"[{DateTime.Now:O}] {message}\r\n"); }
            catch { /* never let a logging error break the bridge */ }
        }
    }
}
