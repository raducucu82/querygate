"""QueryGate backend process entrypoint.

Owns the configured connection and the MCP endpoint and is driven exclusively
over framed JSON on inherited stdin/stdout. Diagnostics go to stderr; only the
dedicated stdout pipe carries protocol frames.
"""

import argparse
import asyncio
import sys

from .ipc import (
    MAX_FRAME,
    READY_EVENT,
    Backend,
    decode_frame,
    error_frame,
    write_frame,
)

DEFAULT_PORT = 8765


def _parse_args(argv):
    parser = argparse.ArgumentParser(prog="backend.querygate.main")
    parser.add_argument(
        "--port",
        type=int,
        default=DEFAULT_PORT,
        help="loopback port for the MCP endpoint (non-secret)",
    )
    return parser.parse_args(argv)


async def _run(backend: Backend, pipe) -> int:
    write_frame(pipe, READY_EVENT)
    stdin = sys.stdin.buffer
    while True:
        line = await asyncio.to_thread(stdin.readline, MAX_FRAME + 1)
        if not line:
            return 0
        line = line.rstrip(b"\r\n")
        if len(line) > MAX_FRAME:
            await _drain(stdin)
            write_frame(
                pipe,
                error_frame(None, "FRAME_TOO_LARGE", "frame exceeds the 65536 byte limit"),
            )
            continue
        try:
            request = decode_frame(line)
        except (ValueError, UnicodeDecodeError):
            write_frame(pipe, error_frame(None, "INVALID_REQUEST", "malformed JSON frame"))
            continue
        response = await backend.dispatch(request)
        write_frame(pipe, response)
        if isinstance(request, dict) and request.get("method") == "shutdown":
            return 0


async def _drain(stdin) -> None:
    """Discard the remainder of an oversized line so framing stays aligned."""
    while True:
        chunk = await asyncio.to_thread(stdin.readline, MAX_FRAME + 1)
        if not chunk or chunk.endswith(b"\n"):
            return


def main(argv=None) -> int:
    args = _parse_args(argv)
    pipe = sys.stdout.buffer  # the only stream carrying protocol frames
    sys.stdout = sys.stderr  # stray prints must not corrupt the pipe
    backend = Backend(args.port, pipe)
    return asyncio.run(_run(backend, pipe))


if __name__ == "__main__":
    raise SystemExit(main())
