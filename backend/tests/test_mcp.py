"""In-process tests for the authenticated MCP server over QueryService."""

import asyncio
import json
import unittest
from contextlib import asynccontextmanager

from fastmcp.exceptions import ToolError
from fastmcp.utilities.asgi_transport import run_asgi_lifespan
from fastmcp.utilities.tests import ASGIServer

from backend.querygate.adapters import (
    AdapterRows, CheckConstraint, ColumnInfo, DefaultConstraint, FakeSqlServerAdapter,
    ForeignKeyInfo, IndexColumn, IndexInfo, TableSchema,
)
from backend.querygate.mcp.server import build_app
from backend.querygate.service import QueryService

TOKEN = "test-token"


@asynccontextmanager
async def _served(bundle):
    """Run the bundle's ASGI app in-process and expose its test surface."""
    async with run_asgi_lifespan(bundle.app):
        yield ASGIServer("http://127.0.0.1/mcp", bundle.app, "streamable-http")


class McpServerTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.adapter = FakeSqlServerAdapter()
        self.service = QueryService(self.adapter)
        self.bundle = build_app(self.service, TOKEN)

    async def test_tool_discovery_exposes_four_tools(self):
        async with _served(self.bundle) as server:
            async with server.client(auth=TOKEN) as client:
                tools = await client.list_tools()
                names = {tool.name for tool in tools}

        for suffix in ("list_connections", "list_tables", "describe_table", "query"):
            self.assertTrue(
                any(name.endswith(suffix) for name in names),
                f"missing tool ending in {suffix!r}: {names}",
            )

    async def test_describe_table_returns_empty_metadata_sections(self):
        async with _served(self.bundle) as server:
            async with server.client(auth=TOKEN) as client:
                result = await client.call_tool(
                    "describe_table",
                    {"connection_id": "default", "schema": "dbo", "table": "Example"},
                )
        self.assertEqual(result.structured_content, {
            "table": "dbo.Example",
            "columns": [],
            "primary_key": [],
            "foreign_keys": [],
            "indexes": [],
            "checks": [],
            "defaults": [],
        })

    async def test_describe_table_returns_constraint_metadata(self):
        self.adapter.schema_result = TableSchema(
            columns=(ColumnInfo("Part", "decimal(12,2)", False),),
            primary_key=("Part",),
            foreign_keys=(ForeignKeyInfo("FK_Part", ("Part",), "other", "Parent", ("Id",)),),
            indexes=(IndexInfo("PK_Example", "CLUSTERED", True, True, False, False, None,
                               (IndexColumn("Part", True),)),),
            checks=(CheckConstraint("CK_Part", "([Part]>(0))"),),
            defaults=(DefaultConstraint("DF_Part", "Part", "((1))"),),
        )
        activity = []
        bundle = build_app(self.service, TOKEN, on_activity=activity.append)
        async with _served(bundle) as server:
            async with server.client(auth=TOKEN) as client:
                result = await client.call_tool(
                    "describe_table",
                    {"connection_id": "default", "schema": "dbo", "table": "Example"},
                )
        self.assertEqual(result.structured_content, {
            "table": "dbo.Example",
            "columns": [{"name": "Part", "type": "decimal(12,2)", "nullable": False}],
            "primary_key": ["Part"],
            "foreign_keys": [{
                "name": "FK_Part", "columns": ["Part"], "referenced_schema": "other",
                "referenced_table": "Parent", "referenced_columns": ["Id"],
            }],
            "indexes": [{
                "name": "PK_Example", "kind": "CLUSTERED", "unique": True, "primary_key": True,
                "unique_constraint": False, "has_filter": False, "filter": None,
                "columns": [{"name": "Part", "descending": True}],
            }],
            "checks": [{"name": "CK_Part", "definition": "([Part]>(0))"}],
            "defaults": [{"name": "DF_Part", "column": "Part", "definition": "((1))"}],
        })
        self.assertEqual(len(activity), 1)
        self.assertEqual(activity[0]["outcome"], "completed")
        self.assertNotIn("CK_Part", json.dumps(activity))
        self.assertNotIn("([Part]>(0))", json.dumps(activity))

    async def test_describe_table_rejects_oversized_metadata_without_partial_output(self):
        self.adapter.schema_result = TableSchema(
            checks=(CheckConstraint("private_name", "x" * 1_100_000),),
        )
        async with _served(self.bundle) as server:
            async with server.client(auth=TOKEN) as client:
                with self.assertRaisesRegex(ToolError, "^RESULT_LIMIT:") as failure:
                    await client.call_tool(
                        "describe_table",
                        {"connection_id": "default", "schema": "dbo", "table": "Example"},
                    )
        self.assertNotIn("private_name", str(failure.exception))

    async def test_missing_or_wrong_token_is_rejected(self):
        async with _served(self.bundle) as server:
            async with server.http_client() as client:
                response = await client.post("/mcp", content=b"{}")
                self.assertEqual(response.status_code, 401)
                response = await client.post(
                    "/mcp",
                    content=b"{}",
                    headers={"Authorization": "Bearer wrong-token"},
                )
                self.assertEqual(response.status_code, 401)

    async def test_unknown_tool_field_is_rejected(self):
        async with _served(self.bundle) as server:
            async with server.client(auth=TOKEN) as client:
                with self.assertRaises(ToolError) as caught:
                    await client.call_tool(
                        "list_tables",
                        {"connection_id": "default", "bogus": 1},
                    )
        self.assertIn("unknown tool argument", str(caught.exception))

    async def test_identifier_schema_is_anchored(self):
        async with _served(self.bundle) as server:
            async with server.client(auth=TOKEN) as client:
                for invalid in ("a b", "foo;DROP", "a" * 129):
                    with self.assertRaises(ToolError) as caught:
                        await client.call_tool(
                            "describe_table",
                            {"connection_id": "default", "schema": invalid, "table": "t"},
                        )
                    self.assertIn("String should match", str(caught.exception))

    async def test_oversized_body_and_foreign_host_are_rejected(self):
        async with _served(self.bundle) as server:
            async with server.http_client() as client:
                auth = {"Authorization": f"Bearer {TOKEN}"}
                oversized = await client.post(
                    "/mcp", content=b"x" * (16_384 + 1), headers=auth
                )
                self.assertEqual(oversized.status_code, 413)
                foreign = await client.post(
                    "/mcp", content=b"{}", headers={"host": "evil.example.com"}
                )
                self.assertEqual(foreign.status_code, 421)

    async def test_query_returns_columns_rows_and_request_id(self):
        async with _served(self.bundle) as server:
            async with server.client(auth=TOKEN) as client:
                result = await client.call_tool(
                    "query",
                    {"connection_id": "default", "sql": "SELECT id FROM items"},
                )

        data = result.data if result.data is not None else result.structured_content
        self.assertEqual(data["columns"], ["id", "label"])
        self.assertEqual(data["rows"], [[1, "synthetic"]])
        self.assertFalse(data["truncated"])
        self.assertEqual(len(data["request_id"]), 32)
        self.assertIsInstance(data["elapsed_ms"], float)

    async def test_query_rejection_raises_sanitized_error(self):
        async with _served(self.bundle) as server:
            async with server.client(auth=TOKEN) as client:
                with self.assertRaises(ToolError) as caught:
                    await client.call_tool(
                        "query",
                        {
                            "connection_id": "default",
                            "sql": "INSERT INTO items VALUES ('SECRET_MARKER')",
                        },
                    )
        message = str(caught.exception)
        self.assertIn("POLICY_REJECTED", message)
        self.assertNotIn("SECRET_MARKER", message)
        self.assertNotIn("INSERT", message)

    async def test_completed_query_activity_includes_submitted_sql(self):
        calls = []
        bundle = build_app(self.service, TOKEN, on_activity=calls.append)
        async with _served(bundle) as server:
            async with server.client(auth=TOKEN) as client:
                await client.call_tool("query", {"connection_id": "default", "sql": "SELECT id FROM items"})
        self.assertEqual(len(calls), 1)
        p = calls[0]
        self.assertEqual(p["operation"], "query")
        self.assertEqual(p["outcome"], "completed")
        self.assertEqual(p["row_count"], 1)
        self.assertIsNone(p["reason_code"])
        self.assertIsInstance(p["duration_ms"], int)
        self.assertIsInstance(p["at"], int)
        self.assertEqual(p.get("sql"), "SELECT id FROM items")
        for key in ("rows", "error", "token", "password"):
            self.assertNotIn(key, p)

    async def test_rejection_emits_rejected_activity_payload(self):
        calls = []
        bundle = build_app(self.service, TOKEN, on_activity=calls.append)
        async with _served(bundle) as server:
            async with server.client(auth=TOKEN) as client:
                with self.assertRaises(ToolError):
                    await client.call_tool("query", {"connection_id": "default", "sql": "INSERT INTO items VALUES ('SECRET_MARKER')"})
        self.assertEqual(len(calls), 1)
        p = calls[0]
        self.assertEqual(p["outcome"], "rejected")
        self.assertEqual(p["reason_code"], "POLICY_REJECTED")
        self.assertEqual(p.get("sql"), "INSERT INTO items VALUES ('SECRET_MARKER')")

    async def test_rejected_query_activity_bounds_sql_before_form_validation(self):
        calls = []
        bundle = build_app(self.service, TOKEN, on_activity=calls.append)
        prefix = "SELECT\n" + "a" * 248
        sql = prefix + "é" + "b" * 9000
        async with _served(bundle) as server:
            async with server.client(auth=TOKEN) as client:
                with self.assertRaises(ToolError):
                    await client.call_tool(
                        "query", {"connection_id": "default", "sql": sql, "extra": True}
                    )
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["outcome"], "rejected")
        self.assertEqual(calls[0].get("sql"), prefix.replace("\n", " "))
        self.assertIs(calls[0].get("sql_truncated"), True)

    async def test_metadata_calls_emit_one_sanitized_activity_record_each(self):
        calls = []
        bundle = build_app(self.service, TOKEN, on_activity=calls.append)
        async with _served(bundle) as server:
            async with server.client(auth=TOKEN) as client:
                await client.call_tool("list_connections")
                await client.call_tool("list_tables", {"connection_id": "default"})
                args = {"connection_id": "default", "schema": "dbo", "table": "private_name"}
                await client.call_tool("describe_table", args)
                self.adapter.describe_unknown = True
                with self.assertRaises(ToolError):
                    await client.call_tool("describe_table", args)
                with self.assertRaises(ToolError):
                    await client.call_tool("describe_table", {**args, "extra": "private_argument"})
        self.assertEqual(
            [(p["operation"], p["outcome"], p["reason_code"]) for p in calls],
            [
                ("list_connections", "completed", None),
                ("list_tables", "completed", None),
                ("describe_table", "completed", None),
                ("describe_table", "rejected", "UNKNOWN_OBJECT"),
                ("describe_table", "rejected", "POLICY_REJECTED"),
            ],
        )
        self.assertNotIn("private_", json.dumps(calls))
        self.assertTrue(all("sql" not in p for p in calls))

    async def test_connected_clients_follow_open_listen_streams(self):
        counts = []
        changed = asyncio.Event()

        def report(count):
            counts.append(count)
            changed.set()

        async def wait_for_count(count):
            async with asyncio.timeout(3):
                while not counts or counts[-1] != count:
                    changed.clear()
                    await changed.wait()

        bundle = build_app(self.service, TOKEN, on_client_count=report)
        try:
            async with _served(bundle) as server:
                async with server.client(auth=TOKEN) as first, server.client(auth=TOKEN) as second:
                    await first.call_tool(
                        "list_connections", meta={"ai.opencode/sessionID": "ignored"}
                    )
                    self.assertEqual(counts, [])
                    async with first.listen(tools_list_changed=True):
                        self.assertEqual(counts, [1])
                        async with second.listen(tools_list_changed=True):
                            self.assertEqual(counts, [1, 2])
                            await first.call_tool(
                                "list_connections", meta={"ai.opencode/sessionID": "ignored"}
                            )
                            self.assertEqual(counts, [1, 2])
                        await wait_for_count(1)
                    await wait_for_count(0)
                    self.assertEqual(counts, [1, 2, 1, 0])
        finally:
            bundle.close_client_streams()


if __name__ == "__main__":
    unittest.main()
