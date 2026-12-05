#!/usr/bin/env python3
"""Exercise both MCP eras over a real subprocess without Google credentials."""

import json
import os
import selectors
import subprocess
import sys

CREDENTIAL_VARIABLES = (
    "GOOGLE_PLAY_SERVICE_ACCOUNT_JSON",
    "GOOGLE_PLAY_SERVICE_ACCOUNT_JSON_PATH",
    "GOOGLE_APPLICATION_CREDENTIALS",
    "GOOGLE_PLAY_PACKAGE_NAME",
)


def smoke(binary, legacy):
    environment = dict(os.environ)
    environment["GOOGLE_PLAY_ENABLE_WRITES"] = "false"
    # The purchase and account switches alone must not open anything: they only add to the write switch.
    environment["GOOGLE_PLAY_ENABLE_PURCHASE_WRITES"] = "1"
    environment["GOOGLE_PLAY_ENABLE_ACCOUNT_ADMIN"] = "1"
    for key in CREDENTIAL_VARIABLES:
        environment.pop(key, None)
    process = subprocess.Popen(
        [binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL, env=environment,
    )
    selector = selectors.DefaultSelector()
    selector.register(process.stdout, selectors.EVENT_READ)
    request_id = 0

    def call(method, params=None):
        nonlocal request_id
        request_id += 1
        params = dict(params or {})
        if not legacy:
            params["_meta"] = {
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": {},
            }
        message = {"jsonrpc": "2.0", "id": request_id, "method": method, "params": params}
        process.stdin.write((json.dumps(message) + "\n").encode())
        process.stdin.flush()
        if not selector.select(timeout=10):
            raise AssertionError(f"Timed out waiting for {method}")
        response = json.loads(process.stdout.readline())
        assert response["id"] == request_id, response
        assert "error" not in response, response
        result = response["result"]
        if not legacy:
            assert result["resultType"] == "complete", result
            assert result["_meta"]["io.modelcontextprotocol/serverInfo"]["name"] == "google-play-store-mcp"
        return result

    try:
        if legacy:
            # Object-valued experimental capabilities, as Codex sends them, must not break the handshake.
            initialized = call("initialize", {
                "protocolVersion": "2025-11-25",
                "capabilities": {
                    "experimental": {"codex/auth-change": {}},
                    "elicitation": {"form": {}, "url": {}},
                },
                "clientInfo": {"name": "ci-smoke", "version": "1"},
            })
            assert initialized["protocolVersion"] == "2025-11-25"
            assert initialized["instructions"]
            process.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/initialized"}\n')
            process.stdin.flush()
        else:
            discovered = call("server/discover")
            assert "2026-07-28" in discovered["supportedVersions"]
            assert discovered["instructions"]
        tools = call("tools/list")
        names = {tool["name"] for tool in tools["tools"]}
        assert "play_release_overview" in names, names
        assert "play_vitals_overview" in names, names
        assert "play_api_get" in names, names
        assert "play_get_orders" in names, names
        assert "play_manage_order" not in names, names
        assert "play_list_users" in names, names
        assert "play_manage_user" not in names, names
        assert all(tool["title"] and tool["annotations"]["readOnlyHint"] for tool in tools["tools"])
        if not legacy:
            assert tools["ttlMs"] == 0 and tools["cacheScope"] == "private"
        # Without credentials a tool call must answer with a readable tool error, not a protocol error.
        called = call("tools/call", {"name": "play_list_tracks", "arguments": {"packageName": "com.example.app"}})
        assert called["isError"] is True, called
        assert "credentials" in called["content"][0]["text"], called
        refund = {"packageName": "com.example.app", "action": "refund", "orderId": "GPA.1234-5678-9012-34567", "confirm": True}
        refused = call("tools/call", {"name": "play_manage_order", "arguments": refund})
        assert refused["isError"] is True, refused
        assert "GOOGLE_PLAY_ENABLE_WRITES" in refused["content"][0]["text"], refused
        assert "GPA.1234-5678-9012-34567" not in refused["content"][0]["text"], refused
        remove = {"developerId": "1234567890123456789", "action": "remove", "email": "user@example.com", "confirm": True}
        refused = call("tools/call", {"name": "play_manage_user", "arguments": remove})
        assert refused["isError"] is True, refused
        assert "GOOGLE_PLAY_ENABLE_WRITES" in refused["content"][0]["text"], refused
        assert "GOOGLE_PLAY_ENABLE_ACCOUNT_ADMIN" not in refused["content"][0]["text"], refused
        assert "user@example.com" not in refused["content"][0]["text"], refused
        # Closing stdin must end the process, so the server exits with its host.
        process.stdin.close()
        assert process.wait(timeout=10) == 0
    finally:
        selector.close()
        if process.poll() is None:
            process.kill()
            process.wait()


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: smoke-mcp.py /absolute/path/google-play-store-mcp")
    smoke(sys.argv[1], legacy=False)
    smoke(sys.argv[1], legacy=True)
    print("MCP 2026-07-28 and legacy stdio smoke checks passed")
