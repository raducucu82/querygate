"""Framed-JSON private IPC for the QueryGate backend process.

The backend owns the configured SQL Server connection and the MCP endpoint and
is controlled exclusively over newline-delimited JSON frames on inherited
stdin/stdout. Every request carries a protocol version, an id, a method, and a
params object; every request with an id receives exactly one response or error
with that id. Unsolicited events (the startup ``ready`` signal) carry ``event``
instead of ``id``.

Secrets stay out of this layer: the password arrives only inside
``connection.test``/``connection.set`` params, the persistent MCP API key may
arrive inside ``mcp.start`` params, and both are held only in memory. They are
never written to stdout, stderr, or logs. Diagnostics log only the method and
request id.
"""

import asyncio
import errno
import json
import secrets
import socket
import sys

import pyodbc
import uvicorn

from .mcp.server import MCPBundle, build_app
from .service import QueryService
from .sqlserver import RealSqlServerAdapter, SqlServerConfig
from .tsql import validate_query

MAX_FRAME: int = 65536
PROTOCOL_VERSION: int = 1
CAPABILITY: str = "querygate-v1"
MCP_HOST: str = "127.0.0.1"

READY_EVENT: dict = {
    "v": PROTOCOL_VERSION,
    "event": "ready",
    "data": {"state": "ready", "cap": CAPABILITY},
}

#: Expected, sanitized error codes surfaced to the operator.
ERROR_CODES: tuple[str, ...] = (
    "AUTH_FAILED",
    "CONNECT_FAILED",
    "NO_CONNECTION",
    "PORT_OCCUPIED",
    "FRAME_TOO_LARGE",
    "INVALID_REQUEST",
    "INTERNAL",
)


class ProtocolError(Exception):
    """An expected protocol failure carrying a sanitized error code."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


def encode_frame(obj: object) -> bytes:
    return (
        json.dumps(obj, ensure_ascii=True, separators=(",", ":"), allow_nan=False) + "\n"
    ).encode("utf-8")


def _valid_api_token(value: object) -> bool:
    if type(value) is not str or not (32 <= len(value) <= 128):
        return False
    return all(
        ("A" <= ch <= "Z") or ("a" <= ch <= "z") or ("0" <= ch <= "9") or ch in "-_"
        for ch in value
    )


def decode_frame(data: bytes) -> object:
    return json.loads(data.decode("utf-8"))


def write_frame(stream, obj: object) -> None:
    stream.write(encode_frame(obj))
    stream.flush()


def error_frame(request_id, code: str, message: str) -> dict:
    return {"v": PROTOCOL_VERSION, "id": request_id, "error": {"code": code, "message": message}}


def _log(method: str, request_id) -> None:
    # R11: diagnostics never include params; only method and id.
    print(f"[querygate] method={method!r} id={request_id!r}", file=sys.stderr, flush=True)


class Backend:
    """Owns config/adapter/service/bundle state and dispatches IPC requests."""

    def __init__(self, port: int, pipe=None) -> None:
        self._port = port
        self._pipe = pipe
        self._config: SqlServerConfig | None = None
        self._adapter: RealSqlServerAdapter | None = None
        self._service: QueryService | None = None
        self._bundle: MCPBundle | None = None
        self._server: uvicorn.Server | None = None
        self._server_task: asyncio.Task | None = None
        self._listener: socket.socket | None = None
        self._token: str | None = None

    def emit_activity(self, payload: dict) -> None:
        # Activity may contain a bounded SQL preview for the operator only.
        self._emit_event("activity", payload)

    def emit_client_count(self, count: int) -> None:
        self._emit_event("client_count", {"count": count})

    def _emit_event(self, event: str, payload: dict) -> None:
        """Write operator data to the inherited private pipe; best-effort only."""
        if self._pipe is None:
            return
        try:
            write_frame(
                self._pipe, {"v": PROTOCOL_VERSION, "event": event, "data": payload}
            )
        except Exception:
            pass

    # -- dispatch -------------------------------------------------------

    async def dispatch(self, request: object) -> dict:
        if not isinstance(request, dict):
            return error_frame(None, "INVALID_REQUEST", "frame must be a JSON object")
        request_id = request.get("id")
        if request.get("v") != PROTOCOL_VERSION:
            return error_frame(request_id, "INVALID_REQUEST", "unsupported protocol version")
        method = request.get("method")
        if not isinstance(method, str):
            return error_frame(request_id, "INVALID_REQUEST", "missing or invalid method")
        params = request.get("params", {})
        if not isinstance(params, dict):
            return error_frame(request_id, "INVALID_REQUEST", "params must be a JSON object")
        handler = _HANDLERS.get(method)
        if handler is None:
            return error_frame(request_id, "INVALID_REQUEST", f"unknown method: {method}")
        _log(method, request_id)
        try:
            result = await handler(self, params)
        except ProtocolError as exc:
            return error_frame(request_id, exc.code, exc.message)
        except Exception:
            return error_frame(request_id, "INTERNAL", "internal error")
        return {"v": PROTOCOL_VERSION, "id": request_id, "result": result}

    # -- helpers --------------------------------------------------------

    @staticmethod
    def _config_from_params(params: dict) -> SqlServerConfig:
        for key in ("host", "database", "username", "password"):
            if not isinstance(params.get(key), str):
                raise ProtocolError("INVALID_REQUEST", f"params.{key} must be a string")
        port = params.get("port")
        if isinstance(port, bool) or not isinstance(port, int) or not 1 <= port <= 65535:
            raise ProtocolError("INVALID_REQUEST", "params.port must be a valid port number")
        return SqlServerConfig(
            host=params["host"],
            port=port,
            database=params["database"],
            username=params["username"],
            password=params["password"],
        )

    def _state(self) -> str:
        if self._config is None:
            return "stopped"
        if self._bundle is not None:
            return "running"
        return "ready"

    # -- handlers -------------------------------------------------------

    async def _connection_test(self, params: dict) -> dict:
        config = self._config_from_params(params)
        try:
            adapter = RealSqlServerAdapter(config)
            with adapter.execute_readonly(validate_query("SELECT 1")):
                pass
        except ValueError:
            raise ProtocolError("CONNECT_FAILED", "could not connect to the server")
        except pyodbc.Error as exc:
            state = exc.args[0] if exc.args else None
            if isinstance(state, str) and state.startswith("28"):
                raise ProtocolError("AUTH_FAILED", "authentication failed")
            raise ProtocolError("CONNECT_FAILED", "could not connect to the server")
        except Exception:
            raise ProtocolError("CONNECT_FAILED", "could not connect to the server")
        return {"ok": True}

    async def _connection_set(self, params: dict) -> dict:
        config = self._config_from_params(params)
        await self._stop_mcp()
        self._config = config
        self._adapter = RealSqlServerAdapter(config)
        self._service = QueryService(self._adapter)
        return {"ok": True}

    async def _connection_clear(self, params: dict) -> dict:
        await self._stop_mcp()
        self._config = None
        self._adapter = None
        self._service = None
        return {"ok": True}

    async def _mcp_start(self, params: dict) -> dict:
        if self._config is None:
            raise ProtocolError("NO_CONNECTION", "no connection is configured")
        if self._bundle is not None:
            return {"token": self._token, "port": self._port}

        port = self._port
        if "port" in params:
            requested_port = params["port"]
            if type(requested_port) is not int or not (1 <= requested_port <= 65535):
                raise ProtocolError("INVALID_REQUEST", "invalid MCP port")
            port = requested_port

        token = None
        if "token" in params:
            requested_token = params["token"]
            if not _valid_api_token(requested_token):
                raise ProtocolError("INVALID_REQUEST", "invalid MCP API key")
            token = requested_token
        if token is None:
            token = secrets.token_urlsafe(32)

        bundle = build_app(
            self._service, token, port=port, on_activity=self.emit_activity,
            on_client_count=self.emit_client_count,
        )

        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        try:
            listener.bind((MCP_HOST, port))
        except OSError as exc:
            listener.close()
            if exc.errno in (errno.EADDRINUSE, 10048) or getattr(
                exc, "winerror", None
            ) in (10013, 10048):
                raise ProtocolError("PORT_OCCUPIED", "the port is already in use")
            raise ProtocolError("PORT_OCCUPIED", "could not bind the port")

        server = uvicorn.Server(
            uvicorn.Config(
                bundle.app,
                proxy_headers=False,
                access_log=False,
                timeout_graceful_shutdown=1,
            )
        )
        task = asyncio.create_task(server.serve(sockets=[listener]))
        while not server.started:
            if task.done():
                bundle.close_client_streams()
                listener.close()
                try:
                    await task
                except Exception:
                    raise ProtocolError("INTERNAL", "the MCP server failed to start")
                raise ProtocolError("INTERNAL", "the MCP server exited before start")
            await asyncio.sleep(0.01)
        await asyncio.sleep(0.05)  # short readiness settle once listening
        await bundle.notify_connection(True)

        self._port = port
        self._bundle = bundle
        self._server = server
        self._server_task = task
        self._listener = listener
        self._token = token
        return {"token": token, "port": port}

    async def _mcp_stop(self, params: dict) -> dict:
        await self._stop_mcp()
        return {"ok": True}

    async def _stop_mcp(self) -> None:
        if self._bundle is None:
            return
        bundle = self._bundle
        server = self._server
        task = self._server_task
        listener = self._listener
        bundle.close_client_streams()
        try:
            await bundle.notify_connection(False)
        except Exception:
            pass
        if server is not None:
            server.should_exit = True
        if task is not None:
            try:
                await task
            except Exception:
                pass
        if listener is not None:
            try:
                listener.close()
            except Exception:
                pass
        self._bundle = None
        self._server = None
        self._server_task = None
        self._listener = None
        self._token = None

    async def _status(self, params: dict) -> dict:
        connection = None
        if self._config is not None:
            connection = {
                "host": self._config.host,
                "port": self._config.port,
                "database": self._config.database,
                "username": self._config.username,
            }
        mcp = {"port": self._port} if self._bundle is not None else None
        return {"state": self._state(), "connection": connection, "mcp": mcp}

    async def _shutdown(self, params: dict) -> dict:
        await self._stop_mcp()
        self._config = None
        self._adapter = None
        self._service = None
        return {"ok": True}


_HANDLERS = {
    "connection.test": Backend._connection_test,
    "connection.set": Backend._connection_set,
    "connection.clear": Backend._connection_clear,
    "mcp.start": Backend._mcp_start,
    "mcp.stop": Backend._mcp_stop,
    "status": Backend._status,
    "shutdown": Backend._shutdown,
}
