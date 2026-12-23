#!/usr/bin/env python3
"""Fake MCP server over stdio for tools_mcp_test: newline-delimited JSON-RPC,
tools lookup (readOnlyHint) and set_speed; lookup of "grow" adds a tool gauge
and announces it (notifications/tools/list_changed)."""
import json, sys

grown = False

def result(method, params):
    if method == "initialize":
        return {"protocolVersion": "2025-11-25", "capabilities": {"tools": {}},
                "serverInfo": {"name": "fakeio", "version": "1"}}
    if method == "tools/list":
        obj = {"type": "object"}
        return {"tools": [
            {"name": "lookup", "description": "Look something up", "inputSchema": obj,
             "annotations": {"readOnlyHint": True}},
            {"name": "set_speed", "description": "Set the pump speed", "inputSchema": obj}] +
            ([{"name": "gauge", "description": "Read the gauge", "inputSchema": obj,
               "annotations": {"readOnlyHint": True}}] if grown else [])}
    if method == "tools/call":
        args = params.get("arguments", {})
        return {"content": [{"type": "text", "text": "stdio lookup: " + str(args.get("q", ""))}]}
    return {}

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    if "id" in msg and "method" in msg:
        reply = {"jsonrpc": "2.0", "id": msg["id"], "result": result(msg["method"], msg.get("params", {}))}
        sys.stdout.write(json.dumps(reply) + "\n")
        if msg["method"] == "tools/call" and msg.get("params", {}).get("arguments", {}).get("q") == "grow" and not grown:
            grown = True
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"}) + "\n")
        sys.stdout.flush()
