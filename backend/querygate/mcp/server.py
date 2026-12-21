"""Authenticated, loopback-only MCP server backed by the real QueryService."""

import time
from dataclasses import asdict, dataclass
from time import perf_counter
from typing import Annotated, Any, Awaitable, Callable, Literal
from uuid import uuid4

from fastmcp import FastMCP
from fastmcp.exceptions import ToolError
from fastmcp.server.auth.providers.jwt import StaticTokenVerifier
from fastmcp.server.middleware import Middleware
from mcp.server.subscriptions import ListenHandler, ServerEvent, SubscriptionBus
from mcp.types import SubscriptionsListenRequestParams
from pydantic import Field

from ..service import MAX_RESPONSE_BYTES, MAX_ROWS, QueryFailure, QueryService
from ..tsql import MAX_SQL_BYTES
from .events import (
    CONNECTION,
    TOOLS_SCOPE,
    ConnectionChanged,
    QueryCompleted,
    QueryGateEvents,
    QueryRejected,
)

HOST = "127.0.0.1"
_CONNECTION = Literal["default"]
_SCHEMA = Annotated[str, Field(pattern=r"^[A-Za-z_][A-Za-z0-9_]{0,127}$")]
_LIMIT = Annotated[int, Field(strict=True, ge=1, le=MAX_ROWS)]
_OFFSET = Annotated[int, Field(strict=True, ge=0, le=MAX_ROWS)]
_SQL = Annotated[str, Field(max_length=MAX_SQL_BYTES)]
_ARGUMENTS = {
    "list_connections": set(),
    "list_tables": {"connection_id", "schema", "limit", "offset"},
    "describe_table": {"connection_id", "schema", "table"},
    "query": {"connection_id", "sql", "row_limit"},
}


class ClientPresence:
    """Count the authenticated listen streams that the SDK has registered."""

    def __init__(self, bus: SubscriptionBus, report: Callable[[int], None]) -> None:
        self._bus = bus
        self._report = report
        self._count = 0

    async def publish(self, event: ServerEvent) -> None:
        await self._bus.publish(event)

    def subscribe(self, listener: Callable[[ServerEvent], None]) -> Callable[[], None]:
        unsubscribe = self._bus.subscribe(listener)
        self._count += 1
        self._report(self._count)
        subscribed = True

        def disconnect() -> None:
            nonlocal subscribed
            if subscribed:
                subscribed = False
                unsubscribe()
                self._count -= 1
                self._report(self._count)

        return disconnect


class ReportedToolError(ToolError):
    def __init__(self, code: str, message: str) -> None:
        super().__init__(f"{code}: {message}")
        self.code = code


class ToolAudit(Middleware):
    """Validate tool arguments and report activity for the private desktop."""

    def __init__(self, on_activity: Callable[[dict], None] | None) -> None:
        self._on_activity = on_activity

    async def on_list_tools(self, context, call_next):
        tools = await call_next(context)
        return [
            tool.model_copy(
                update={"parameters": {**tool.parameters, "additionalProperties": False}}
            )
            for tool in tools
        ]

    async def on_call_tool(self, context, call_next):
        name = context.message.name
        if name not in _ARGUMENTS:
            return await call_next(context)

        started = perf_counter()
        arguments = context.message.arguments or {}
        sql = arguments.get("sql") if name == "query" else None
        try:
            if set(arguments) - _ARGUMENTS[name]:
                raise ReportedToolError("POLICY_REJECTED", "unknown tool argument")
            result = await call_next(context)
            if name == "describe_table":
                # Count both the text content and the structured copy.
                body = result.model_dump_json(ensure_ascii=True, exclude_defaults=True)
                if len(body) > MAX_RESPONSE_BYTES:
                    raise ReportedToolError("RESULT_LIMIT", "Table metadata exceeds the response limit.")
        except Exception as exc:
            code = exc.code if isinstance(exc, ReportedToolError) else "QUERY_FAILED"
            self._report(name, started, reason_code=code, sql=sql)
            raise

        data = result.structured_content if name == "query" else None
        self._report(name, started, query_data=data, sql=sql)
        return result

    def _report(
        self, name: str, started: float, *, reason_code: str | None = None,
        query_data: dict | None = None, sql: object = None,
    ) -> None:
        if self._on_activity is None:
            return
        data = query_data or {}
        elapsed_ms = data.get("elapsed_ms")
        if elapsed_ms is None:
            elapsed_ms = (perf_counter() - started) * 1000
        payload = {
            "at": int(time.time() * 1000),
            "operation": name,
            "outcome": "completed" if reason_code is None else "rejected",
            "reason_code": reason_code,
            "duration_ms": int(elapsed_ms),
            "row_count": len(data.get("rows", ())),
            "truncated": data.get("truncated", False),
        }
        if isinstance(sql, str) and sql:
            # Rejected input may exceed the query limit. Bound work before encoding,
            # and replace nonprinting characters for the desktop's inline preview.
            max_preview_bytes = 256
            preview = "".join(
                char if char.isprintable() else " " for char in sql[:max_preview_bytes]
            ).encode("utf-8")
            payload["sql"] = preview[:max_preview_bytes].decode("utf-8", errors="ignore")
            payload["sql_truncated"] = len(sql) > max_preview_bytes or len(preview) > max_preview_bytes
        self._on_activity(payload)


@dataclass
class MCPBundle:
    mcp: FastMCP
    app: Any
    notify_connection: Callable[[bool], Awaitable[None]]
    client_listener: ListenHandler | None

    def close_client_streams(self) -> None:
        if self.client_listener is not None:
            self.client_listener.close()


def _failure(failure: QueryFailure) -> ToolError:
    return ReportedToolError(failure.code, failure.message)


def build_app(
    service: QueryService,
    token: str,
    *,
    port: int = 8765,
    on_activity: Callable[[dict], None] | None = None,
    on_client_count: Callable[[int], None] | None = None,
) -> MCPBundle:
    """Build the FastMCP server, its tools, events, and the ASGI application."""
    mcp = FastMCP(
        "QueryGate",
        strict_input_validation=True,
        auth=StaticTokenVerifier(
            tokens={token: {"client_id": "querygate", "scopes": [TOOLS_SCOPE]}},
            required_scopes=[TOOLS_SCOPE],
        ),
    )
    mcp.add_middleware(ToolAudit(on_activity))

    client_listener = None
    if on_client_count is not None:
        # FastMCP 4.2 exposes its standard subscription bus on the low-level
        # server. Keep that bus and the SDK handler's filtering and limits.
        protocol = mcp._mcp_server
        if protocol.subscriptions is not None:
            client_listener = ListenHandler(ClientPresence(protocol.subscriptions, on_client_count))
            protocol.add_request_handler(
                "subscriptions/listen", SubscriptionsListenRequestParams, client_listener
            )

    @mcp.tool
    def list_connections() -> dict:
        """List the single configured agent-visible connection."""
        return {
            "connections": [
                {
                    "id": CONNECTION,
                    "name": "SQL Server",
                    "dialect": "tsql",
                    "available": True,
                }
            ]
        }

    @mcp.tool
    def list_tables(
        connection_id: _CONNECTION,
        schema: _SCHEMA | None = None,
        limit: _LIMIT = 100,
        offset: _OFFSET = 0,
    ) -> dict:
        """List readable tables in the configured database."""
        result = service.list_tables(schema, limit=limit, offset=offset)
        if isinstance(result, QueryFailure):
            raise _failure(result)
        return {
            "tables": [{"schema": t.schema, "name": t.name, "kind": t.kind} for t in result],
            "next_offset": None,
        }

    @mcp.tool
    def describe_table(connection_id: _CONNECTION, schema: _SCHEMA, table: _SCHEMA) -> dict:
        """Describe columns, keys, indexes, and constraints of one table.

        Foreign keys point out from this table. Index columns are ordered keys
        only. Definitions may be null when hidden by database permissions.
        """
        result = service.describe_table(schema, table)
        if isinstance(result, QueryFailure):
            raise _failure(result)
        return {
            "table": f"{schema}.{table}",
            "columns": [
                {"name": c.name, "type": c.data_type, "nullable": c.nullable}
                for c in result.columns
            ],
            "primary_key": list(result.primary_key),
            "foreign_keys": [asdict(key) for key in result.foreign_keys],
            "indexes": [
                {
                    "name": index.name,
                    "kind": index.kind,
                    "unique": index.is_unique,
                    "primary_key": index.is_primary_key,
                    "unique_constraint": index.is_unique_constraint,
                    "has_filter": index.has_filter,
                    "filter": index.filter,
                    "columns": [asdict(column) for column in index.columns],
                }
                for index in result.indexes
            ],
            "checks": [asdict(check) for check in result.checks],
            "defaults": [asdict(default) for default in result.defaults],
        }

    events = QueryGateEvents(emit_buffer=10)
    mcp.add_extension(events)
    events.event("db.query.completed")(QueryCompleted)
    events.event("db.query.rejected")(QueryRejected)
    events.event("db.connection.changed")(ConnectionChanged)

    @mcp.tool
    async def query(connection_id: _CONNECTION, sql: _SQL, row_limit: _LIMIT = 100) -> dict:
        """Run one read-only T-SQL query against the configured database."""
        request_id = uuid4().hex
        started = perf_counter()
        result = service.query(sql, row_limit=row_limit)
        elapsed_ms = round((perf_counter() - started) * 1000, 3)
        if isinstance(result, QueryFailure):
            await events.emit(
                QueryRejected(
                    request_id=request_id,
                    connection_id=CONNECTION,
                    reason_code=result.code,
                ),
                event_id=request_id,
            )
            raise _failure(result)
        await events.emit(
            QueryCompleted(
                request_id=request_id,
                connection_id=CONNECTION,
                duration_ms=elapsed_ms,
                row_count=len(result.rows),
                truncated=result.truncated,
            ),
            event_id=request_id,
        )
        return {
            "columns": list(result.columns),
            "rows": [list(row) for row in result.rows],
            "truncated": result.truncated,
            "request_id": request_id,
            "elapsed_ms": elapsed_ms,
        }

    async def notify_connection(available: bool) -> None:
        """Emit a sanitized db.connection.changed event."""
        await events.emit(
            ConnectionChanged(connection_id=CONNECTION, available=available),
            event_id=uuid4().hex,
        )

    app = mcp.http_app(
        path="/mcp",
        transport="streamable-http",
        json_response=False,
        stateless_http=True,
        host_origin_protection=True,
        allowed_hosts=[HOST],
        allowed_origins=[f"http://{HOST}:{port}"],
        max_request_body_size=16_384,
    )
    return MCPBundle(mcp=mcp, app=app, notify_connection=notify_connection, client_listener=client_listener)
