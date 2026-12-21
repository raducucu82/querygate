"""Sanitized SEP-3415 event payload models and the authorized events extension.

Event payloads carry only the fields declared on each model below — never SQL
text, result rows, or raw exception strings. Every event method is authorized
against the single ``tools:read`` scope shared with the tool surface.
"""

from dataclasses import replace

from fastmcp.server.dependencies import get_access_token
from fastmcp_events import EventsExtension
from mcp.shared.exceptions import MCPError
from pydantic import BaseModel

from ..service import ErrorCode

CONNECTION = "default"
TOOLS_SCOPE = "tools:read"


class QueryCompleted(BaseModel):
    """A read-only query completed."""

    request_id: str
    connection_id: str
    duration_ms: float
    row_count: int
    truncated: bool


class QueryRejected(BaseModel):
    """A read-only query was rejected by policy or failed to execute."""

    request_id: str
    connection_id: str
    reason_code: ErrorCode


class ConnectionChanged(BaseModel):
    """The configured connection's availability changed."""

    connection_id: str
    available: bool


class QueryGateEvents(EventsExtension):
    """Authorize every events method with the single tools:read scope."""

    def methods(self):
        return tuple(self.authorize(binding) for binding in super().methods())

    @staticmethod
    def authorize(binding):
        async def handler(context, params):
            token = get_access_token()
            if token is None or TOOLS_SCOPE not in token.scopes:
                raise MCPError(code=-32024, message="tools:read scope required")
            return await binding.handler(context, params)

        return replace(binding, handler=handler)
