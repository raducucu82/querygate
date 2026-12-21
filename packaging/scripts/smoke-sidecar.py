r"""Live smoke test for the frozen QueryGate backend sidecar.

Spawns ``dist\QueryGate\backend\querygate-backend.exe`` directly (no venv, no
repo on the child's import path, no host Python) and drives the framed-JSON IPC
against the disposable SQL Server fixture. Mirrors ``backend/tests/test_ipc.py``.

Prints ``PASS <check>`` / ``FAIL <check>`` and a ``N/N checks passed`` summary.
Exit 0 only when every check passes; exit 1 otherwise.
"""

import asyncio
import json
import os
import pathlib
import queue
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]
CONFIG_PATH = ROOT / "backend" / "tests" / "fixture_config.json"
DEFAULT_SIDECAR = ROOT / "dist" / "QueryGate" / "backend" / "querygate-backend.exe"

PASSES = 0
FAILS = 0


class _LaunchFailed(Exception):
    """Sidecar launch raised; skip the check body and proceed to cleanup."""


def _pass(msg: str) -> None:
    global PASSES
    PASSES += 1
    print(f"PASS {msg}")


def _fail(msg: str) -> None:
    global FAILS
    FAILS += 1
    print(f"FAIL {msg}")


def _check(cond: bool, msg: str) -> None:
    if cond:
        _pass(msg)
    else:
        _fail(msg)


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def _clean_env() -> dict:
    """Prove the frozen exe needs no venv, no repo, no host Python."""
    env = dict(os.environ)
    for key in ("PYTHONPATH", "PYTHONHOME", "PYTHONNOUSERSITE", "VIRTUAL_ENV"):
        env.pop(key, None)
    path_entries = env.get("PATH", "").split(os.pathsep)
    env["PATH"] = os.pathsep.join(
        entry
        for entry in path_entries
        if "python" not in entry.lower() and ".venv" not in entry.lower()
    )
    return env


async def _mcp_calls(url: str, token: str):
    """Run the two query tool calls over streamable-http and return results."""
    import httpx2  # noqa: F401  (must precede the transport import)
    from fastmcp import Client
    from fastmcp.client.transports.http import StreamableHttpTransport
    from fastmcp.exceptions import ToolError

    client = Client(StreamableHttpTransport(url, auth=token))
    async with client:
        completed = await client.call_tool(
            "query",
            {"connection_id": "default", "sql": "SELECT COUNT(*) AS n FROM sales.Orders"},
        )
        rejected = None
        try:
            await client.call_tool(
                "query",
                {"connection_id": "default", "sql": "DELETE FROM sales.Orders"},
            )
        except ToolError as exc:
            rejected = exc
    return completed, rejected


def main() -> int:
    global PASSES, FAILS

    if not CONFIG_PATH.exists():
        print("SKIP fixture_config.json not present")
        return 0

    cfg = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
    password = cfg["password"]
    conn_params = {
        "host": cfg["host"],
        "port": cfg["port"],
        "database": cfg["database"],
        "username": cfg["login"],
        "password": password,
    }

    sidecar = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else DEFAULT_SIDECAR
    if not sidecar.exists():
        print(f"FAIL sidecar not found: {sidecar}")
        return 1

    port = _free_port()
    mcp_port = _free_port()
    while mcp_port == port:
        mcp_port = _free_port()
    expected_token = "qg-smoke-token-" + "a" * 28
    tmpdir = None
    proc = None
    out_q = queue.Queue()
    stdout_lines: list[bytes] = []
    stderr_lines: list[bytes] = []
    threads: list[threading.Thread] = []
    token = expected_token

    def _pump(stream, sink, q=None):
        for line in iter(stream.readline, b""):
            sink.append(line)
            if q is not None:
                q.put(line)
        if q is not None:
            q.put(b"")  # EOF sentinel

    def send(method: str, params: dict, rid: int) -> bool:
        data = json.dumps(
            {"v": 1, "id": rid, "method": method, "params": params}, separators=(",", ":")
        ) + "\n"
        try:
            proc.stdin.write(data.encode("utf-8"))
            proc.stdin.flush()
            return True
        except Exception:
            return False

    def read_frame(label: str, timeout: float = 15):
        try:
            line = out_q.get(timeout=timeout)
        except queue.Empty:
            _fail(f"{label}: timed out waiting for a frame")
            return None
        if not line:
            _fail(f"{label}: backend closed stdout before sending a frame")
            return None
        try:
            return json.loads(line.decode("utf-8"))
        except Exception:
            _fail(f"{label}: undecodable frame")
            return None

    try:
        # Create the temp cwd and spawn the sidecar inside the try so that a launch
        # failure still reaches the finally below (cleanup) and the script exits 1
        # with a clear FAIL instead of leaking qg-smoke-* and a raw traceback.
        tmpdir = tempfile.mkdtemp(prefix="qg-smoke-")
        try:
            proc = subprocess.Popen(
                [str(sidecar), "--port", str(port)],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                cwd=tmpdir,
                env=_clean_env(),
            )
        except Exception as exc:  # noqa: BLE001 - report clearly, skip the body
            _fail(f"sidecar launch failed: {type(exc).__name__}: {exc}")
            raise _LaunchFailed

        threads.append(threading.Thread(target=_pump, args=(proc.stdout, stdout_lines, out_q), daemon=True))
        threads.append(threading.Thread(target=_pump, args=(proc.stderr, stderr_lines), daemon=True))
        for t in threads:
            t.start()

        # Check 1: ready event.
        ready = read_frame("ready")
        if ready is not None:
            _check(
                ready.get("v") == 1
                and ready.get("event") == "ready"
                and ready.get("data") == {"state": "ready", "cap": "querygate-v1"},
                "first frame is the ready event with expected data",
            )

        # Check 2: connection.test.
        if send("connection.test", conn_params, 1):
            resp = read_frame("connection.test")
            _check(
                resp is not None and resp.get("id") == 1 and resp.get("result") == {"ok": True},
                "connection.test returns ok",
            )
        else:
            _fail("connection.test: could not write to stdin")

        # Check 3: connection.set.
        if send("connection.set", conn_params, 2):
            resp = read_frame("connection.set")
            _check(
                resp is not None and resp.get("id") == 2 and resp.get("result") == {"ok": True},
                "connection.set returns ok",
            )
        else:
            _fail("connection.set: could not write to stdin")

        # Check 4: mcp.start uses the supplied persistent API key and port.
        if send("mcp.start", {"port": mcp_port, "token": expected_token}, 3):
            resp = read_frame("mcp.start")
            if resp is not None and resp.get("id") == 3 and isinstance(resp.get("result"), dict):
                result = resp["result"]
                token = result.get("token")
                _check(
                    token == expected_token and result.get("port") == mcp_port,
                    "mcp.start uses the supplied API key and port",
                )
            else:
                _fail("mcp.start: missing result")
        else:
            _fail("mcp.start: could not write to stdin")

        # Check 5: MCP query tool calls over streamable-http.
        if token is not None:
            try:
                completed, rejected = asyncio.run(_mcp_calls(f"http://127.0.0.1:{mcp_port}/mcp", token))
            except Exception as exc:  # noqa: BLE001 - surface any transport failure
                _fail(f"MCP client calls raised {type(exc).__name__}: {exc}")
                completed = rejected = None

            if completed is not None:
                data = completed.data if completed.data is not None else completed.structured_content
                if isinstance(data, dict):
                    rows = data.get("rows")
                    _check(rows == [[7]], "SELECT COUNT(*) returns the value 7")
                else:
                    _fail("completed query did not return structured content")
            else:
                _fail("completed query produced no result")

            if rejected is not None:
                message = str(rejected)
                _check(
                    "POLICY_REJECTED" in message and "DELETE" not in message,
                    "DELETE query raises ToolError with POLICY_REJECTED and no SQL text",
                )
            else:
                _fail("DELETE query did not raise ToolError")

        # Check 6: the two private activity frames.
        activities: list[dict] = []
        activity_deadline = time.monotonic() + 15.0
        while len(activities) < 2:
            remaining = activity_deadline - time.monotonic()
            if remaining <= 0:
                _fail("fewer than two activity frames before timeout")
                break
            frame = read_frame("activity", timeout=remaining)
            if frame is None:
                break  # read_frame already recorded the failure
            if frame.get("event") == "activity":
                activities.append(frame)
            # else: unsolicited/unknown event frame — skip it and keep reading

        act1 = activities[0] if activities else None
        act2 = activities[1] if len(activities) > 1 else None
        if act1 is not None and act1.get("event") == "activity":
            data = act1.get("data") or {}
            _check(
                data.get("outcome") == "completed"
                and isinstance(data.get("duration_ms"), int)
                and isinstance(data.get("at"), int)
                and isinstance(data.get("row_count"), int)
                and data.get("row_count", 0) >= 1
                and data.get("reason_code") is None
                and data.get("sql") == "SELECT COUNT(*) AS n FROM sales.Orders",
                "first activity frame includes the completed SQL preview",
            )
        else:
            _fail("first activity frame missing or not an activity event")

        if act2 is not None and act2.get("event") == "activity":
            data = act2.get("data") or {}
            _check(
                data.get("outcome") == "rejected"
                and data.get("reason_code") == "POLICY_REJECTED"
                and data.get("row_count") == 0
                and data.get("truncated") is False
                and data.get("sql") == "DELETE FROM sales.Orders",
                "second activity frame includes the rejected SQL preview",
            )
        else:
            _fail("second activity frame missing or not an activity event")

        if act1 is not None and act2 is not None:
            serialized = json.dumps([act1, act2], separators=(",", ":"))
            leaked = any(s in serialized for s in (password, token))
            _check(not leaked, "activity frames contain no password or token")

        # Check 7: shutdown and clean exit.
        if send("shutdown", {}, 9000):
            resp = read_frame("shutdown")
            _check(
                resp is not None and resp.get("result") == {"ok": True},
                "shutdown returns ok",
            )
        else:
            _fail("shutdown: could not write to stdin")

        try:
            code = proc.wait(timeout=20)
            _check(code == 0, "sidecar exits 0 after shutdown")
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            _fail("sidecar did not exit after shutdown")

        for t in threads:
            t.join(timeout=5)

        stderr = b"".join(stderr_lines).decode("utf-8", errors="replace")
        if password in stderr:
            _fail("stderr contains the fixture password")
        else:
            _pass("stderr does not contain the fixture password")

        if FAILS > 0:
            redacted = stderr
            for secret in (password, token):
                if isinstance(secret, str) and secret:
                    redacted = redacted.replace(secret, "<redacted>")
            tail = redacted[-4000:]
            print("--- stderr tail (redacted) ---")
            print(tail)
    except _LaunchFailed:
        pass
    finally:
        if proc is not None:
            if proc.poll() is None:
                proc.kill()
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    pass
            try:
                proc.stdin.close()
            except Exception:
                pass
        for t in threads:
            if t.is_alive():
                t.join(timeout=5)
        if proc is not None:
            for stream in (proc.stdin, proc.stdout, proc.stderr):
                try:
                    stream.close()
                except Exception:
                    pass
        if tmpdir is not None:
            shutil.rmtree(tmpdir, ignore_errors=True)

    total = PASSES + FAILS
    print(f"{PASSES}/{total} checks passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
