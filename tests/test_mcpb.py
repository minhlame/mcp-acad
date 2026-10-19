"""End-to-end test of the packed AutoCAD MCP bundle over stdio, the way an MCP host runs it.

    python tests/test_mcpb.py installer/stage/MCP-ACAD.mcpb

Unpacks the bundle, starts the server from its manifest (${__dirname} and user_config
defaults substituted), then checks the manifest, the handshake and version, that the tool
list matches the manifest, the schemas, and that the system tool answers without AutoCAD
(the server falls back to the headless ezdxf backend). Run by installer\build.ps1.
"""

import asyncio
import json
import os
import re
import shutil
import sys
import zipfile

from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CJK = re.compile(r'[　-〿㐀-䶿一-鿿＀-￯]')
failures = []


def check(cond, what):
    print(("  PASS  " if cond else "  FAIL  ") + what)
    if not cond:
        failures.append(what)


async def main(bundle):
    # Not %TEMP%: the Microsoft Store Python redirects AppData writes into its own sandbox,
    # where an unpacked .exe is invisible to (and cannot be started by) Windows.
    workdir = os.path.join(ROOT, "installer", "build", "mcpb-test")
    shutil.rmtree(workdir, ignore_errors=True)
    with zipfile.ZipFile(bundle) as z:
        z.extractall(workdir)
    manifest = json.load(open(os.path.join(workdir, "manifest.json"), encoding="utf-8"))
    defaults = {k: str(v.get("default", "")).lower() if isinstance(v.get("default"), bool)
                else str(v.get("default", "")) for k, v in manifest.get("user_config", {}).items()}

    def subst(s):
        s = s.replace("${__dirname}", workdir)
        return re.sub(r"\$\{user_config\.(\w+)\}", lambda m: defaults.get(m.group(1), ""), s)

    cfg = manifest["server"]["mcp_config"]
    command = subst(cfg["command"])
    env = {**os.environ, **{k: subst(v) for k, v in cfg.get("env", {}).items()}}
    print(f"Server: {command}")

    print("Manifest")
    check(manifest["manifest_version"] == "0.3", "manifest_version is 0.3")
    check(manifest["author"]["name"] == "Archetype Vietnam BIM Team 2026", "author name")
    check(manifest.get("compatibility", {}).get("platforms") == ["win32"], "platforms is win32")
    check(os.path.exists(os.path.join(workdir, manifest["icon"])), "icon exists")
    check(os.path.exists(os.path.join(workdir, manifest["server"]["entry_point"])), "entry_point exists")
    check(not CJK.search(json.dumps(manifest, ensure_ascii=False)), "no Chinese text in the manifest")

    params = StdioServerParameters(command=command, args=[subst(a) for a in cfg.get("args", [])], env=env)
    async with stdio_client(params) as (read, write):
        async with ClientSession(read, write) as session:
            init = await asyncio.wait_for(session.initialize(), 120)
            print("Server")
            check(init.serverInfo.version == manifest["version"],
                  f"server reports version {init.serverInfo.version}")
            tools = {t.name: t for t in (await session.list_tools()).tools}
            declared = {t["name"] for t in manifest["tools"]}
            check(set(tools) == declared, f"tool list matches the manifest ({len(tools)} tools)")
            check(all(t.inputSchema.get("type") == "object" for t in tools.values()),
                  "every tool has an object input schema")
            r = await asyncio.wait_for(session.call_tool("system", {"operation": "status"}), 120)
            text = r.content[0].text if r.content else ""
            check(not r.isError and "backend" in text.lower(), f"system status answers: {text[:70]!r}")
            r = await session.call_tool("system", {"operation": "no_such_operation"})
            text = r.content[0].text if r.content else ""
            check("no_such_operation" in text or r.isError, f"unknown operation is reported: {text[:70]!r}")

    print(f"\n{'FAILED' if failures else 'OK'}: {len(failures)} failure(s)")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main(sys.argv[1])))
