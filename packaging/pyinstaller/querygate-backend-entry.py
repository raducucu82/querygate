"""Frozen entry point for the bundled QueryGate backend sidecar."""

from querygate.main import main

if __name__ == "__main__":
    raise SystemExit(main())
