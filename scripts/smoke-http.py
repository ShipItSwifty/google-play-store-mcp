"""Exercise the authenticated loopback transport without Play credentials."""
import http.client
import json
import os
import secrets
import socket
import subprocess
import sys
import time

with socket.socket() as probe:
    probe.bind(("127.0.0.1", 0))
    port = probe.getsockname()[1]
token = secrets.token_hex(32)
environment = {k: v for k, v in os.environ.items() if not k.startswith("GOOGLE_")}
environment.update(GOOGLE_PLAY_HTTP_PORT=str(port), GOOGLE_PLAY_HTTP_TOKEN=token)


def call(method, headers=None, path="/mcp"):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    meta = {"io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": {}}
    body = json.dumps(dict(jsonrpc="2.0", id=1, method=method, params={"_meta": meta}))
    fields = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream",
              "Mcp-Method": method, "MCP-Protocol-Version": "2026-07-28",
              "Authorization": "Bearer " + token}
    fields.update(headers or {})
    try:
        connection.request("POST", path, body, fields)
        response = connection.getresponse()
        return response.status, response.read()
    finally:
        connection.close()


server = subprocess.Popen([sys.argv[1], "--http"], env=environment)
try:
    for attempt in range(100):
        try:
            status, body = call("server/discover", {"Authorization": "Bearer invalid"})
            assert status == 401, status
            break
        except ConnectionRefusedError:
            assert server.poll() is None
            time.sleep(0.05)
    else:
        raise TimeoutError("HTTP listener did not start")
    assert call("tools/list", {"Origin": "https://example.test"})[0] == 403
    assert call("tools/list", {"Host": "example.test"})[0] == 403
    assert call("tools/list", path="/other")[0] == 404
    assert call("tools/list", {"Mcp-Method": "tools/call"})[0] == 400
    for method in ["server/discover", "tools/list"]:
        status, body = call(method)
        assert status == 200, (status, body[:250])
        result = json.loads(body)["result"]
        if method == "tools/list":
            assert result["tools"] and all(t["annotations"]["readOnlyHint"] for t in result["tools"])
        else:
            assert "2026-07-28" in result["supportedVersions"]
    print("Loopback HTTP checks passed")
finally:
    server.terminate()
    server.wait(timeout=5)
