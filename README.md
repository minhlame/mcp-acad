# AutoCAD MCP Server

MCP server for AutoCAD LT automation and headless DXF generation.

Two backends, one API:

| Backend | Runtime | Requires AutoCAD? | Screenshot |
|---------|---------|-------------------|------------|
| **File IPC** | Windows Python | Yes — AutoCAD LT 2024+ (Windows) | Win32 PrintWindow |
| **ezdxf** | Any platform | No (headless) | matplotlib render |

The server exposes **8 consolidated tools** (`drawing`, `entity`, `layer`, `block`, `annotation`, `pid`, `view`, `system`) over the MCP stdio transport. An MCP client (Claude Desktop, Claude Code, etc.) connects and drives AutoCAD through natural-language requests.

## Prerequisites (File IPC backend)

- **Windows 10/11** (the File IPC backend uses Win32 APIs for focus-free window messaging)
- **AutoCAD LT 2024 or newer** — AutoLISP support was added in LT 2024 for Windows. AutoCAD LT for Mac exists but does **not** support AutoLISP.
- **Python 3.10+** (Windows native — not WSL Python)
- **uv** package manager ([install guide](https://docs.astral.sh/uv/getting-started/installation/))

> The ezdxf headless backend works on any platform (Linux, macOS, WSL) for offline DXF generation without AutoCAD installed.

## Quick Start

### 1. Clone and install

```powershell
git clone https://github.com/minhlame/mcp-acad.git
cd mcp-acad
uv sync
```

### 2. Load the LISP dispatcher in AutoCAD LT

Open AutoCAD LT and load `mcp_dispatch.lsp` using **APPLOAD**:

1. Type `APPLOAD` in the AutoCAD command line
2. Browse to `<repo>/lisp-code/mcp_dispatch.lsp`
3. Click **Load**
4. You should see: `=== MCP Dispatch v3.1 loaded ===` and `Ready for commands via (c:mcp-dispatch)`

> **Tip:** Add the file to your AutoCAD Startup Suite (in the APPLOAD dialog) so it loads automatically with every drawing.

### 3. Configure your MCP client

Add to your MCP client configuration (e.g. Claude Desktop `claude_desktop_config.json`):

```json
{
  "mcpServers": {
    "autocad-mcp": {
      "command": "C:\\path\\to\\mcp-acad\\.venv\\Scripts\\python.exe",
      "args": ["-m", "autocad_mcp"],
      "env": { "AUTOCAD_MCP_BACKEND": "auto" }
    }
  }
}
```

**Key points:**

- The `command` must point to the **Windows Python** inside the project venv (not WSL python).
- `AUTOCAD_MCP_BACKEND` can be `auto` (default — tries File IPC, falls back to ezdxf), `file_ipc` (requires AutoCAD), or `ezdxf` (headless only).

#### Running from WSL

If your MCP client runs in WSL (e.g. Claude Code), launch the server through `cmd.exe` so it runs as a native Windows process:

```json
{
  "mcpServers": {
    "autocad-mcp": {
      "type": "stdio",
      "command": "cmd.exe",
      "args": ["/d", "/s", "/c", "cd /d C:\\path\\to\\mcp-acad && .venv\\Scripts\\python.exe -m autocad_mcp"],
      "env": { "AUTOCAD_MCP_BACKEND": "auto" }
    }
  }
}
```

### 4. Verify

From your MCP client, call:

```
system(operation="status")
```

You should see `backend: "file_ipc"` if AutoCAD is running, or `backend: "ezdxf"` for headless mode.

## Tools

### `drawing` — File/drawing management

| Operation | Description | File IPC | ezdxf |
|-----------|-------------|----------|-------|
| `create` | Reset to clean drawing (erase all + purge) | Yes | Yes |
| `open` | Open an existing drawing | Yes | Yes (DXF) |
| `info` | Get entity count and layers | Yes | Yes |
| `save` | Save current drawing (to path if given) | Yes | Yes |
| `save_as_dxf` | Export as DXF | Yes | Yes |
| `plot_pdf` | Plot to PDF | Yes | No |
| `purge` | Purge unused objects | Yes | Yes |
| `get_variables` | Get system variables by name | Yes | Yes |
| `undo` | Undo last operation | Yes | No |
| `redo` | Redo last undone operation | Yes | No |

### `entity` — Entity CRUD + modification

**Create:** `create_line`, `create_circle`, `create_polyline`, `create_rectangle`, `create_arc`, `create_ellipse`, `create_mtext`, `create_hatch`

**Read:** `list`, `count`, `get`

**Modify:** `copy`, `move`, `rotate`, `scale`, `mirror`, `offset`\*, `array`, `fillet`\*, `chamfer`\*, `erase`

> \* `offset`, `fillet`, `chamfer` are File IPC only (not supported in ezdxf headless backend).

### `layer` — Layer management

`list`, `create`, `set_current`, `set_properties`, `freeze`, `thaw`, `lock`, `unlock`

### `block` — Block operations

| Operation | File IPC | ezdxf |
|-----------|----------|-------|
| `list` | Yes | Yes |
| `insert` | Yes | Yes |
| `insert_with_attributes` | Yes | Yes |
| `get_attributes` | Yes | Yes |
| `update_attribute` | Yes | Yes |
| `define` | No | Yes |

### `annotation` — Text, dimensions, leaders

`create_text`, `create_dimension_linear`, `create_dimension_aligned`, `create_dimension_angular`, `create_dimension_radius`, `create_leader`

### `pid` — P&ID operations (CTO symbol library)

`setup_layers`, `insert_symbol`, `list_symbols`, `draw_process_line`, `connect_equipment`, `add_flow_arrow`, `add_equipment_tag`, `add_line_number`, `insert_valve`, `insert_instrument`, `insert_pump`, `insert_tank`

> P&ID symbol insertion requires the [CAD Tools Online](https://www.cadtoolsonline.com/) (CTO) P&ID Symbol Library installed at `C:\PIDv4-CTO\`. The ezdxf backend has built-in CTO library support. For the File IPC backend, some P&ID operations require additional LISP helpers — see the P&ID section in the wiki for setup details.

### `view` — Viewport and screenshot

| Operation | Description |
|-----------|-------------|
| `zoom_extents` | Zoom to show all entities |
| `zoom_window` | Zoom to a specified window |
| `get_screenshot` | Capture current AutoCAD view as PNG |

Screenshots use `PrintWindow` (Win32) for the File IPC backend — works even when AutoCAD is minimized or in the background. The ezdxf backend renders via matplotlib.

### `system` — Server management

`status`, `health`, `get_backend`, `runtime`, `init`, `execute_lisp`

> `execute_lisp` runs arbitrary AutoLISP code (File IPC only). Pass `data: {code: "(+ 1 2)"}`. This turns the server into an extensible automation platform — any valid AutoLISP expression can be executed.

### `send_code_to_autocad` — Run C# inside full AutoCAD

The AutoCAD counterpart of `send_code_to_revit` / `send_code_to_navisworks`. Sends the body of

```csharp
public static object Execute(Document document, Database database, Editor editor,
                             Transaction transaction, object[] parameters)
```

to the **AutoCAD MCP Bridge** add-in, which compiles it with Roslyn and runs it on AutoCAD's main thread with the drawing locked and `transaction` already started. The transaction commits when the code returns and rolls back if it throws; `dry_run: true` always rolls back. The return value comes back as JSON.

Requires **full AutoCAD 2021–2027** (AutoCAD LT cannot load .NET add-ins). The add-in is built three times and AutoCAD loads the matching one: .NET Framework 4.8 for 2021–2024, .NET 8 for 2025–2026, .NET 10 for 2027. It does not use the File IPC backend, so it works without `mcp_dispatch.lsp`.

The Windows installer (below) installs the add-in. From a clone, install it with (needs the .NET 10 SDK, which `installer\build.ps1` downloads to `installer\.tools`; no admin rights):

```powershell
addin\Install-Addin.ps1
addin\Install-Addin.ps1 -Uninstall
```

It installs to `%APPDATA%\Autodesk\ApplicationPlugins\AcadMcpBridge.bundle` and loads with every AutoCAD start-up. Type `MCPBRIDGE` in AutoCAD to check that it is listening on `http://localhost:8766/`. The listener only accepts local requests without a browser `Origin` header, so web pages cannot reach it. Log: `%TEMP%\autocad_mcp_bridge.log`.

## Architecture

```
MCP Client (Claude)
    │  stdio (JSON-RPC)
    ▼
Python MCP Server (autocad_mcp)
    │
    ├── File IPC Backend ──► %USERPROFILE%/.autocad_mcp/*.json ──► mcp_dispatch.lsp (AutoCAD LT)
    │   PostMessageW(WM_CHAR) to MDIClient — no focus steal
    │
    ├── ezdxf Backend ──► in-memory DXF (headless, no AutoCAD needed)
    │
    └── send_code_to_autocad ──► HTTP localhost:8766 ──► AcadMcpBridge.dll (full AutoCAD)
```

The File IPC backend sends keystrokes to AutoCAD's MDIClient window via `PostMessageW(WM_CHAR)`, triggering the `(c:mcp-dispatch)` AutoLISP command. This approach does **not** steal window focus — you can continue working in other applications while automation runs.

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `AUTOCAD_MCP_BACKEND` | `auto` | Backend selection: `auto`, `file_ipc`, `ezdxf` |
| `AUTOCAD_MCP_IPC_DIR` | `%USERPROFILE%/.autocad_mcp` | Directory for IPC command/result JSON files (must match on both Python and LISP sides) |
| `AUTOCAD_MCP_IPC_TIMEOUT` | `10.0` | IPC command timeout in seconds (1-300) |
| `AUTOCAD_MCP_ONLY_TEXT` | `false` | Disable screenshot capture (text feedback only) |
| `AUTOCAD_MCP_BRIDGE_PORT` | `8766` | Port of the .NET bridge add-in. Set it as a Windows user environment variable so AutoCAD sees the same value |

> **Note:** `mcp_dispatch.lsp` reads the same `AUTOCAD_MCP_IPC_DIR` / `USERPROFILE` variables, so both sides agree by default. If you set `AUTOCAD_MCP_IPC_DIR` only in the MCP client config, AutoCAD won't see it — set it as a Windows user environment variable instead, or edit `*mcp-ipc-dir*` in `mcp_dispatch.lsp` to match. Avoid folders under `AppData` if you use Microsoft Store Python: it redirects those writes into its own package folder, where AutoCAD can't see them.

## Windows installer (Claude Desktop)

`AutoCAD-MCP-Setup-<version>.exe` installs everything for one user, without admin rights and without Python:

- the MCP server as a Claude Desktop extension (`MCP-ACAD.mcpb`, a frozen `autocad-mcp.exe`); the last page of Setup opens it so Claude Desktop shows its install prompt
- the AutoCAD MCP Bridge add-in for full AutoCAD 2021–2027
- `mcp_dispatch.lsp` in `%LOCALAPPDATA%\Programs\AutoCAD MCP\lisp-code` (load it with `APPLOAD`)

Close AutoCAD before installing or uninstalling: it locks the add-in. Uninstalling removes the add-in and the LISP files; remove the extension in Claude Desktop > Settings > Extensions.

### Portable package (no EXE)

For PCs that block the Setup program or ask for admin rights, `AutoCAD-MCP-<version>-Portable.zip` installs the same files in the same places with PowerShell only: extract it and double-click `Install.cmd` (`Install.cmd -SkipClaude` leaves Claude Desktop alone, `Install.cmd -Uninstall` removes it). `Install-AutoCAD-MCP.ps1` also adds `MCP-ACAD.mcpb` to Claude Desktop directly with `Install-ClaudeExtension.ps1` (adapted from ArcheTools); if Claude Desktop is open it opens the `.mcpb` instead, so Claude shows its install prompt. It creates Start menu shortcuts for the guide and for uninstalling.

Build it with:

```powershell
installer\build.ps1          # -> installer\dist\AutoCAD-MCP-Setup-<version>.exe and AutoCAD-MCP-<version>-Portable.zip
installer\pack-portable.ps1  # re-pack only the zip from installer\stage, after editing the install scripts
```

It needs Python 3.10+, Node.js (for `npx @anthropic-ai/mcpb`) and Inno Setup 6 (without it only the EXE is skipped), and downloads the .NET 10 SDK and .NET 8 runtime into `installer\.tools` on first run. The version comes from `pyproject.toml`. Headless screenshots (matplotlib) are not included; the frozen server skips them.

## Development

```powershell
uv sync
uv run pytest tests/ -v
```

Headless screenshots need the optional extra: `pip install -e .[render]`.

## AutoCAD LT AutoLISP Compatibility

AutoLISP was added to AutoCAD LT in the **2024 release (Windows only)**. AutoCAD LT for Mac does not support AutoLISP.

| Supported (LT 2024+ Windows) | Not Supported |
|-------------------------------|---------------|
| `.lsp` / `.fas` / `.vlx` / `.dcl` | VLIDE (Visual LISP IDE) |
| All `vl-*` utility functions | `vlax-*` (ActiveX/COM) |
| File I/O (`open`, `read-line`, etc.) | Express Tools |
| Entity access (`entget`, `entmod`, etc.) | 3D operations |
| Selection sets | AutoLISP on Mac |

The `mcp_dispatch.lsp` dispatcher is fully compatible with LT 2024+.

## What's New in v3.1

- **`execute_lisp`** — Run arbitrary AutoLISP code via temp file pattern. Turns the server from a fixed command set into an extensible automation platform.
- **Undo / Redo** — Single-step undo and redo via `drawing` tool.
- **Drawing open** — Open existing `.dwg` files programmatically (FILEDIA suppressed).
- **Drawing create** — Now resets current drawing (erase all + purge) instead of `_.NEW`, preserving the LISP dispatcher namespace.
- **Drawing save with path** — `save` with a `path` parameter uses SAVEAS; without path uses QSAVE.
- **`get_variables` fix** — Respects the `names` parameter; returns requested variables with proper type handling.
- **Polyline/leader fix** — Point arrays properly encoded via semicolon-delimited format.
- **ESC prefix** — Sends 2x ESC before each dispatch to cancel stale pending commands from prior timeouts.
- **UTF-8/cp1252 fallback** — Handles non-ASCII characters in LISP result files (AutoCAD writes Windows-1252).
- **Configurable IPC timeout** — `AUTOCAD_MCP_IPC_TIMEOUT` env var (1–300 seconds, default 10).
- **Thread-safe backend init** — `asyncio.Lock` prevents parallel initialization races.

## License

MIT
