"""Private-IPC integration tests for the backend process.

These spawn ``backend.querygate.main`` as a subprocess and drive it over
newline-delimited JSON frames on stdin/stdout, using the disposable fixture
credentials. They skip cleanly when the fixture config is absent.

The password-leak test is the security net: it uses a synthetic marker
password and asserts the marker never appears on stdout or stderr.
"""

import asyncio
import json
import pathlib
import queue
import socket
import subprocess
import sys
import threading
import unittest
from urllib import error as urlerror
from urllib import request as urlrequest

_ROOT = pathlib.Path(__file__).resolve().parents[2]
_CONFIG_PATH = pathlib.Path(__file__).with_name("fixture_config.json")


def _load_config() -> dict:
    return json.loads(_CONFIG_PATH.read_text(encoding="utf-8"))


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def _http_status(url: str, token: str) -> int:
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
            return resp.status
    except urlerror.HTTPError as exc:
        return exc.code


async def _call_query(url: str, token: str, sql: str) -> None:
    """Run one `query` tool call over streamable-http; swallow a policy ToolError."""
    import httpx2  # noqa: F401  (ensures the transport's deps resolve)
    from fastmcp import Client
    from fastmcp.client.transports.http import StreamableHttpTransport
    from fastmcp.exceptions import ToolError
    client = Client(StreamableHttpTransport(url, auth=token))
    async with client:
        try:
            await client.call_tool("query", {"connection_id": "default", "sql": sql})
        except ToolError:
            pass


class BackendClient:
    """Spawn and drive one backend process over the framed-JSON protocol."""

    def __init__(self, port: int) -> None:
        self.port = port
        self.proc: subprocess.Popen | None = None
        self._out: queue.Queue = queue.Queue()
        self._stdout_lines: list[bytes] = []
        self._stderr_lines: list[bytes] = []
        self._threads: list[threading.Thread] = []

    def __enter__(self) -> "BackendClient":
        self.proc = subprocess.Popen(
            [sys.executable, "-B", "-m", "backend.querygate.main", "--port", str(self.port)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            cwd=str(_ROOT),
        )

        def _pump(stream, sink, out_queue=None):
            for line in iter(stream.readline, b""):
                sink.append(line)
                if out_queue is not None:
                    out_queue.put(line)
            if out_queue is not None:
                out_queue.put(b"")  # EOF sentinel

        self._threads.append(
            threading.Thread(
                target=_pump, args=(self.proc.stdout, self._stdout_lines, self._out), daemon=True
            )
        )
        self._threads.append(
            threading.Thread(target=_pump, args=(self.proc.stderr, self._stderr_lines), daemon=True)
        )
        for thread in self._threads:
            thread.start()
        return self

    def __exit__(self, *exc_info) -> None:
        if self.proc is not None and self.proc.poll() is None:
            self.proc.kill()
        try:
            self.proc.stdin.close()
        except Exception:
            pass
        if self.proc is not None:
            self.proc.wait(timeout=10)
        for thread in self._threads:
            thread.join(timeout=5)
        self._close_pipes()

    def _close_pipes(self) -> None:
        if self.proc is None:
            return
        for stream in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
            try:
                stream.close()
            except Exception:
                pass

    def read_frame(self, timeout: float = 15) -> dict:
        try:
            line = self._out.get(timeout=timeout)
        except queue.Empty:
            raise AssertionError("timed out waiting for a backend frame")
        if not line:
            raise AssertionError("backend closed stdout before sending a frame")
        return json.loads(line.decode("utf-8"))

    def send(self, frame: dict) -> None:
        data = (json.dumps(frame, separators=(",", ":")) + "\n").encode("utf-8")
        self.proc.stdin.write(data)
        self.proc.stdin.flush()

    def send_raw(self, data: bytes) -> None:
        self.proc.stdin.write(data)
        self.proc.stdin.flush()

    def request(self, method: str, params: dict, rid: int = 1) -> dict:
        self.send({"v": 1, "id": rid, "method": method, "params": params})
        return self.read_frame()

    def shutdown(self, timeout: float = 20) -> tuple[int, dict]:
        self.send({"v": 1, "id": 9000, "method": "shutdown", "params": {}})
        response = self.read_frame(timeout)
        try:
            code = self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            raise AssertionError("backend did not exit after shutdown")
        for thread in self._threads:
            thread.join(timeout=5)
        self._close_pipes()
        return code, response

    def stdout_text(self) -> str:
        return b"".join(self._stdout_lines).decode("utf-8", errors="replace")

    def stderr_text(self) -> str:
        return b"".join(self._stderr_lines).decode("utf-8", errors="replace")


class BackendEmitActivityTests(unittest.TestCase):
    def test_emit_activity_writes_sanitized_frame(self):
        import io

        from backend.querygate.ipc import Backend, decode_frame

        pipe = io.BytesIO()
        Backend(8765, pipe=pipe).emit_activity({
            "at": 1734737400123, "outcome": "completed", "reason_code": None,
            "duration_ms": 38, "row_count": 5, "truncated": False,
        })
        frame = decode_frame(pipe.getvalue().rstrip(b"\n"))
        self.assertEqual(frame["v"], 1)
        self.assertEqual(frame["event"], "activity")
        self.assertEqual(frame["data"]["outcome"], "completed")
        self.assertNotIn("sql", frame["data"])


@unittest.skipUnless(_CONFIG_PATH.exists(), "SQL Server fixture config not present")
class BackendIpcTests(unittest.TestCase):
    def _conn_params(self) -> dict:
        data = _load_config()
        return {
            "host": data["host"],
            "port": data["port"],
            "database": data["database"],
            "username": data["login"],
            "password": data["password"],
        }

    def _ready(self, client: BackendClient) -> None:
        frame = client.read_frame()
        self.assertEqual(frame["v"], 1)
        self.assertEqual(frame.get("event"), "ready")
        self.assertEqual(frame["data"], {"state": "ready", "cap": "querygate-v1"})

    def test_handshake_and_status(self):
        with BackendClient(_free_port()) as backend:
            self._ready(backend)
            frame = backend.request("status", {})
            self.assertEqual(frame["v"], 1)
            self.assertEqual(frame["id"], 1)
            self.assertEqual(frame["result"]["state"], "stopped")
            self.assertIsNone(frame["result"]["connection"])
            self.assertIsNone(frame["result"]["mcp"])
            code, _ = backend.shutdown()
            self.assertEqual(code, 0)

    def test_connection_set_then_status(self):
        with BackendClient(_free_port()) as backend:
            self._ready(backend)
            params = self._conn_params()
            frame = backend.request("connection.set", params)
            self.assertEqual(frame["result"], {"ok": True})
            self.assertNotIn(params["password"], json.dumps(frame))

            status = backend.request("status", {})["result"]
            self.assertEqual(status["state"], "ready")
            self.assertEqual(status["connection"]["host"], params["host"])
            self.assertEqual(status["connection"]["port"], params["port"])
            self.assertEqual(status["connection"]["database"], params["database"])
            self.assertEqual(status["connection"]["username"], params["username"])
            self.assertNotIn("password", status["connection"])
            self.assertIsNone(status["mcp"])
            backend.shutdown()

    def test_mcp_start_returns_token_and_binds_loopback(self):
        port = _free_port()
        with BackendClient(port) as backend:
            self._ready(backend)
            self.assertEqual(backend.request("connection.set", self._conn_params())["result"], {"ok": True})

            result = backend.request("mcp.start", {})["result"]
            self.assertIsInstance(result["token"], str)
            self.assertGreaterEqual(len(result["token"]), 32)
            self.assertEqual(result["port"], port)

            base = f"http://127.0.0.1:{port}/mcp"
            self.assertNotEqual(_http_status(base, result["token"]), 401)
            self.assertEqual(_http_status(base, "wrong-token"), 401)

            backend.request("mcp.stop", {})
            code, _ = backend.shutdown()
            self.assertEqual(code, 0)

    def test_mcp_start_uses_supplied_token_and_port(self):
        launch_port = _free_port()
        first_port = _free_port()
        second_port = _free_port()
        first_token = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789_-AbCdEf"[:43]
        second_token = "Z9yX8wV7uT6sR5qP4oN3mM2lL1kK0jJ1iI2hH3gG4fF5e"[:43]
        with BackendClient(launch_port) as backend:
            self._ready(backend)
            self.assertEqual(backend.request("connection.set", self._conn_params())["result"], {"ok": True})

            result = backend.request("mcp.start", {"port": first_port, "token": first_token})["result"]
            self.assertEqual(result, {"token": first_token, "port": first_port})
            base = f"http://127.0.0.1:{first_port}/mcp"
            self.assertNotEqual(_http_status(base, first_token), 401)
            self.assertEqual(_http_status(base, second_token), 401)
            self.assertEqual(backend.request("status", {})["result"]["mcp"]["port"], first_port)

            backend.request("mcp.stop", {})
            result = backend.request("mcp.start", {"port": second_port, "token": second_token})["result"]
            self.assertEqual(result, {"token": second_token, "port": second_port})
            base = f"http://127.0.0.1:{second_port}/mcp"
            self.assertNotEqual(_http_status(base, second_token), 401)
            self.assertEqual(_http_status(base, first_token), 401)

            backend.request("mcp.stop", {})
            code, _ = backend.shutdown()
            self.assertEqual(code, 0)

    def test_mcp_start_rejects_invalid_token_and_port(self):
        with BackendClient(_free_port()) as backend:
            self._ready(backend)
            self.assertEqual(backend.request("connection.set", self._conn_params())["result"], {"ok": True})
            bad_params = [
                {"token": "too-short"},
                {"token": "x" * 32 + "="},
                {"token": 12345},
                {"token": None},
                {"port": 0},
                {"port": 65536},
                {"port": "8765"},
                {"port": True},
            ]
            for index, params in enumerate(bad_params, start=1):
                frame = backend.request("mcp.start", params, rid=100 + index)
                self.assertIn("error", frame)
                self.assertEqual(frame["error"]["code"], "INVALID_REQUEST")
                self.assertNotIn("x" * 32, json.dumps(frame))
            self.assertIsNone(backend.request("status", {})["result"]["mcp"])
            backend.shutdown()

    def test_mcp_start_requires_connection(self):
        with BackendClient(_free_port()) as backend:
            self._ready(backend)
            frame = backend.request("mcp.start", {})
            self.assertIn("error", frame)
            self.assertEqual(frame["error"]["code"], "NO_CONNECTION")
            code, _ = backend.shutdown()
            self.assertEqual(code, 0)

    def test_mcp_start_reports_port_occupied(self):
        blocker = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        blocker.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        blocker.bind(("127.0.0.1", 0))
        blocker.listen(1)
        port = blocker.getsockname()[1]
        try:
            with BackendClient(port) as backend:
                self._ready(backend)
                self.assertEqual(backend.request("connection.set", self._conn_params())["result"], {"ok": True})
                frame = backend.request("mcp.start", {})
                self.assertIn("error", frame)
                self.assertEqual(frame["error"]["code"], "PORT_OCCUPIED")
                backend.shutdown()
        finally:
            blocker.close()

    def test_shutdown_exits_cleanly(self):
        with BackendClient(_free_port()) as backend:
            self._ready(backend)
            backend.request("connection.set", self._conn_params())
            backend.request("mcp.start", {})
            backend.request("mcp.stop", {})
            code, response = backend.shutdown()
            self.assertEqual(response["result"], {"ok": True})
            self.assertEqual(code, 0)

    def test_password_never_leaks_to_stderr(self):
        marker = "S3CR3T-MARKER-7f3a9c81"
        params = {
            "host": "127.0.0.1",
            "port": 11433,
            "database": "QueryGateTest",
            "username": "qg_test",
            "password": marker,
        }
        with BackendClient(_free_port()) as backend:
            self._ready(backend)
            backend.request("connection.set", params)
            code, _ = backend.shutdown()
            self.assertEqual(code, 0)
            self.assertNotIn(marker, backend.stdout_text())
            self.assertNotIn(marker, backend.stderr_text())

    def test_connection_test_ok_and_does_not_store(self):
        with BackendClient(_free_port()) as backend:
            self._ready(backend)
            self.assertEqual(backend.request("connection.test", self._conn_params())["result"], {"ok": True})
            status = backend.request("status", {})["result"]
            self.assertEqual(status["state"], "stopped")
            self.assertIsNone(status["connection"])
            backend.shutdown()

    def test_connection_test_wrong_password_auth_failed(self):
        params = self._conn_params()
        params["password"] = "definitely-wrong-password"
        with BackendClient(_free_port()) as backend:
            self._ready(backend)
            frame = backend.request("connection.test", params)
            self.assertIn("error", frame)
            self.assertEqual(frame["error"]["code"], "AUTH_FAILED")
            backend.shutdown()

    def test_connection_test_unreachable_connect_failed(self):
        params = self._conn_params()
        params["port"] = 1  # nothing listens on loopback:1
        with BackendClient(_free_port()) as backend:
            self._ready(backend)
            frame = backend.request("connection.test", params)
            self.assertIn("error", frame)
            self.assertEqual(frame["error"]["code"], "CONNECT_FAILED")
            backend.shutdown()

    def test_oversized_frame_reports_and_keeps_framing(self):
        with BackendClient(_free_port()) as backend:
            self._ready(backend)
            backend.send_raw(b"x" * 70000 + b"\n")
            frame = backend.read_frame()
            self.assertIn("error", frame)
            self.assertEqual(frame["error"]["code"], "FRAME_TOO_LARGE")
            self.assertIsNone(frame["id"])  # id is not recoverable from an oversized frame
            # The drain must keep framing aligned: a following valid frame parses.
            status = backend.request("status", {})["result"]
            self.assertEqual(status["state"], "stopped")
            backend.shutdown()

    def test_malformed_json_returns_invalid_request(self):
        with BackendClient(_free_port()) as backend:
            self._ready(backend)
            backend.send_raw(b"{not valid json}\n")
            frame = backend.read_frame()
            self.assertIn("error", frame)
            self.assertEqual(frame["error"]["code"], "INVALID_REQUEST")
            backend.shutdown()

    def test_unknown_method_echoes_request_id(self):
        with BackendClient(_free_port()) as backend:
            self._ready(backend)
            frame = backend.request("no.such.method", {}, rid=42)
            self.assertIn("error", frame)
            self.assertEqual(frame["error"]["code"], "INVALID_REQUEST")
            self.assertEqual(frame["id"], 42)
            backend.shutdown()

    def test_bad_version_echoes_request_id(self):
        with BackendClient(_free_port()) as backend:
            self._ready(backend)
            backend.send({"v": 2, "id": 77, "method": "status", "params": {}})
            frame = backend.read_frame()
            self.assertIn("error", frame)
            self.assertEqual(frame["error"]["code"], "INVALID_REQUEST")
            self.assertEqual(frame["id"], 77)
            backend.shutdown()

    def test_query_emits_activity_event_over_pipe(self):
        port = _free_port()
        with BackendClient(port) as backend:
            self._ready(backend)
            self.assertEqual(backend.request("connection.set", self._conn_params())["result"], {"ok": True})
            result = backend.request("mcp.start", {})["result"]
            asyncio.run(_call_query(f"http://127.0.0.1:{port}/mcp", result["token"],
                                    "SELECT COUNT(*) FROM sales.Customers"))
            frame = backend.read_frame()
            self.assertEqual(frame["event"], "activity")
            self.assertEqual(frame["data"]["outcome"], "completed")
            self.assertGreaterEqual(frame["data"]["row_count"], 1)
            self.assertEqual(frame["data"]["sql"], "SELECT COUNT(*) FROM sales.Customers")
            self.assertIs(frame["data"]["sql_truncated"], False)
            backend.shutdown()

    def test_rejected_query_emits_rejected_activity_over_pipe(self):
        port = _free_port()
        with BackendClient(port) as backend:
            self._ready(backend)
            self.assertEqual(backend.request("connection.set", self._conn_params())["result"], {"ok": True})
            result = backend.request("mcp.start", {})["result"]
            asyncio.run(_call_query(f"http://127.0.0.1:{port}/mcp", result["token"],
                                    "DELETE FROM sales.Orders"))
            frame = backend.read_frame()
            self.assertEqual(frame["event"], "activity")
            self.assertEqual(frame["data"]["outcome"], "rejected")
            self.assertEqual(frame["data"]["reason_code"], "POLICY_REJECTED")
            self.assertEqual(frame["data"]["sql"], "DELETE FROM sales.Orders")
            backend.shutdown()


if __name__ == "__main__":
    unittest.main()
