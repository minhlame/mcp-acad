"""HTTP client for the AutoCAD .NET bridge add-in (addin/).

The add-in runs inside full AutoCAD and listens on localhost; it is separate
from the File IPC backend, so send_code_to_autocad works whether or not
mcp_dispatch.lsp is loaded.
"""

from __future__ import annotations

import json
import urllib.error
import urllib.request
from typing import Any

from autocad_mcp.config import BRIDGE_PORT

NOT_REACHABLE_HINT = (
    "The AutoCAD MCP Bridge add-in is not answering on localhost:{port}. Check that full "
    "AutoCAD 2021-2027 or a product built on it (Civil 3D, Plant 3D, ...) is open "
    "(AutoCAD LT cannot run .NET add-ins), that the add-in is installed "
    "(addin/Install-Addin.ps1), and type MCPBRIDGE in AutoCAD to see its status."
)


def post(path: str, payload: dict[str, Any], timeout: float) -> dict[str, Any]:
    """POST JSON to the bridge; connection problems come back as an error dict."""
    request = urllib.request.Request(
        f"http://localhost:{BRIDGE_PORT}{path}",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        # The bridge reports its own failures as JSON with a 4xx/5xx status.
        try:
            return json.loads(e.read().decode("utf-8"))
        except (ValueError, OSError):
            return {"error": f"HTTP {e.code}", "detail": e.reason}
    except (urllib.error.URLError, ConnectionError) as e:
        return {"error": "bridge_not_reachable", "detail": str(e),
                "hint": NOT_REACHABLE_HINT.format(port=BRIDGE_PORT)}
    except TimeoutError:
        return {"error": "timeout", "detail": f"No answer from AutoCAD within {timeout:.0f} s",
                "hint": "AutoCAD may be showing a dialog or running a long command."}
