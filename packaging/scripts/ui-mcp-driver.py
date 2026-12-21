"""Drives the QueryGate MCP endpoint for ui-e2e.ps1.

Reads {"url": ..., "token": ...} from stdin and prints only sanitized result
booleans as JSON. Never prints the token or the URL.
"""

import asyncio
import json
import sys
from urllib import error as urlerror
from urllib import request as urlrequest

import httpx2  # noqa: F401  (loads the httpx2 transport package FastMCP uses)
from fastmcp import Client
from fastmcp.client.transports.http import StreamableHttpTransport
from fastmcp.exceptions import ToolError


def http_status(url: str, token: str) -> int:
    req = urlrequest.Request(
        url,
        data=b"{}",
        method="POST",
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
        },
    )
    try:
        with urlrequest.urlopen(req, timeout=10) as resp:
            return int(resp.status)
    except urlerror.HTTPError as exc:
        return int(exc.code)


async def drive(request):
    result = {"query_ok": False, "count_ok": False, "delete_rejected": False}
    transport = StreamableHttpTransport(request["url"], auth=request["token"])
    async with Client(transport) as client:
        if request.get("mode") == "metadata":
            await client.call_tool("list_connections")
            await client.call_tool("list_tables", {"connection_id": "default"})
            args = {"connection_id": "default", "schema": "sales", "table": "Orders"}
            described = await client.call_tool("describe_table", args)
            data = described.structured_content
            metadata_ok = (
                isinstance(data, dict)
                and data.get("primary_key") == ["OrderId"]
                and any(
                    index.get("primary_key")
                    and [column.get("name") for column in index["columns"]] == ["OrderId"]
                    for index in data.get("indexes", [])
                )
                and all(isinstance(data.get(key), list) for key in ("foreign_keys", "checks", "defaults"))
                and any(
                    column.get("name") == "Amount" and column.get("type") == "decimal(12,2)"
                    for column in data.get("columns", [])
                )
            )
            try:
                await client.call_tool("describe_table", {**args, "table": "QueryGateMissingTable"})
            except ToolError as exc:
                return {"metadata_ok": metadata_ok, "missing_rejected": "UNKNOWN_OBJECT" in str(exc)}
            return {"metadata_ok": metadata_ok, "missing_rejected": False}

        response = await client.call_tool(
            "query",
            {
                "connection_id": "default",
                "sql": "SELECT COUNT(*) AS n FROM sales.Orders",
            },
        )
        data = getattr(response, "data", None)
        if data is None:
            data = getattr(response, "structured_content", None)
        result["query_ok"] = data is not None
        result["count_ok"] = isinstance(data, dict) and data.get("rows") == [[7]]
        try:
            await client.call_tool(
                "query",
                {"connection_id": "default", "sql": "DELETE FROM sales.Orders"},
            )
        except Exception as exc:  # noqa: BLE001 - message is inspected, never printed
            result["delete_rejected"] = "POLICY_REJECTED" in str(exc)
    reject_token = request.get("reject_token")
    if isinstance(reject_token, str) and reject_token:
        result["old_token_rejected"] = http_status(request["url"], reject_token) == 401
    return result


async def hold_presence(request):
    transport = StreamableHttpTransport(request["url"], auth=request["token"])
    async with Client(transport) as client:
        async with client.listen(tools_list_changed=True):
            await asyncio.to_thread(sys.stdin.read)


def main():
    try:
        if sys.argv[1:] == ["--hold-presence"]:
            asyncio.run(hold_presence(json.loads(sys.stdin.readline())))
            return 0
        request = json.loads(sys.stdin.read())
        result = asyncio.run(drive(request))
    except Exception:  # noqa: BLE001 - never echo request data
        print(json.dumps({"query_ok": False, "count_ok": False, "delete_rejected": False}))
        return 2
    print(json.dumps(result))
    return 0 if all(result.values()) else 2


if __name__ == "__main__":
    sys.exit(main())
