# QueryGate

Read [querygate-design.md](querygate-design.md) before changing architecture or behavior. It is the initial project specification; the confirmed decisions and local commands below supplement it.

## Current scope

- **Phase 0:** Resolve the remaining design decisions and prove compatibility before implementing the application. Use a fake database adapter and synthetic credentials for local spikes.
- **SQL Server is the first database engine.** A disposable SQL Server 2022 Express container (Docker Linux, synthetic data only, loopback-only) is the development/test endpoint. Confirm its version, deployment type, and available read-only protections before finalizing the adapter. Tests against a real SQL Server deployment remain a separate, isolated environment. Never use production endpoints, credentials, or data for development or tests.
- **Test SQL Server fixture:** do not set up or touch the disposable container without explicit operator approval and Docker with Linux containers. If Docker is unavailable, the test SQL Server cannot be set up. Keep fixture credentials out of version control and never reuse them for a real server.
- **Windows x64 is the development environment.** Use Zig 0.17.0 with NanoUI v0.16.0 for the desktop spike. OpenCode v2.6.6 was observed on this workstation; confirm the actual deployment and record the versions that pass the spikes.
- The MCP spike must prove authenticated tool discovery and calls plus genuine SEP-3415 push and reconnect with the actual OpenCode client. The desktop spike must prove one launch, bundled backend startup, private IPC, readiness, shutdown, and child cleanup. A toolchain smoke test does not count as either spike.

## Local development

Run these commands from the workspace root in PowerShell:

```powershell
# Python 3.13: create the environment only if .venv is absent.
if (-not (Test-Path -LiteralPath '.venv')) {
    py -3.13 -m venv .venv
}
& .\.venv\Scripts\python.exe --version
& .\.venv\Scripts\python.exe -m pip --version

# Zig: keep the full Windows x64 distribution under .tools\zig\0.17.0.
$env:ZIG_GLOBAL_CACHE_DIR = Join-Path $PWD.Path '.zig-cache\global'
$env:ZIG_LOCAL_CACHE_DIR = Join-Path $PWD.Path '.zig-cache\local'
& .\.tools\zig\0.17.0\zig.exe version
```

- Run all project Python commands and package installs with `.\.venv\Scripts\python.exe`. Do not modify global Python or use `pip install --user`.
- For building, verifying, or deploying the packaged Windows x64 bundle (`dist\QueryGate\` and its versioned zip, PyInstaller sidecar, sidecar launch resolution), see `packaging/README.md`.
- Invoke the project-local Zig executable by path. Use `x86_64-windows-gnu` for the desktop spike and set the cache variables in the shell that runs the build. Do not change global `PATH`.
- Keep `.venv/`, `.tools/`, `.zig-cache/`, and `zig-out/` out of version control.

## Security invariants

- Keep all database operations behind one trusted Python backend policy and the configured adapters. Require exactly one recognized, dialect-specific statement and recursively allowlist the entire AST. Execute only the validated representation. Reject unknown or ambiguous syntax, writes, side effects, arbitrary destinations, and policy overrides. Apply native read-only controls where available and fail closed if an expected control cannot be established. SQL Server's `ApplicationIntent=ReadOnly` is routing intent, not write prevention.
- Keep agent-facing MCP authenticated, loopback-only, and limited to the four approved read tools and authorized Events. Validate Host and Origin as applicable. Keep operator administration and credential entry on the trusted desktop side and inherited private IPC. Never put database credentials in OpenCode, HTTP, command lines, environment variables, config files, logs, or diagnostics. Password persistence (owner-approved 2026-12-21) is Windows Credential Manager only, per-user generic credentials `QueryGate/connection/<profile-id>`, written/read solely by the desktop process; non-secret profile metadata is `%LOCALAPPDATA%\QueryGate\connections.json`. Never store passwords in that JSON or anywhere else; accept and document that Credential Manager/DPAPI does not protect against same-user processes. The persistent MCP API key (owner-approved 2026-12-21) is separate and not a database credential: per-user generic credential `QueryGate/mcp/api-key`, passed to the backend only in `mcp.start` params, shown/copyable in the desktop to configure OpenCode (Overview config JSON while running, Settings display/copy/regenerate with confirmation), while the non-secret MCP port lives in `%LOCALAPPDATA%\QueryGate\settings.json`; never write the API key into either JSON, logs, argv, or env, and regenerating stops MCP and invalidates the old key.
- Enforce query, result, concurrency, and event limits. Treat SQL, metadata, results, errors, and event payloads as untrusted data. Keep audit records and Events sanitized; omit SQL text, result rows, raw errors, and secrets by default. Automations require operator opt-in and use the same policy as interactive queries.
- Treat OpenCode's deny-by-default tool permissions as defense in depth. Same-user process separation and loopback authentication do not isolate credentials from arbitrary local code. Document and verify the actual isolation and database protections before proposing live use.
- The disposable SQL Server test fixture is an approved exception: a one-time bootstrap `MSSQL_SA_PASSWORD` environment variable is allowed for the local synthetic container only, with immediate interactive rotation. This exception never extends to real servers, whose credentials stay isolated from the agent.
- The disposable fixture's synthetic credentials may live in the git-ignored `backend/tests/fixture_config.json` (never committed) for the local container only; the real adapter never reads or stores real-server credentials. The synthetic "QueryGate Test CA" is trusted in the current-user certificate store only (never the machine store) so the adapter keeps `TrustServerCertificate=no` with full chain and hostname verification. The adapter uses pyodbc + Microsoft ODBC Driver 17: pymssql encrypts without verifying the certificate chain and is not used.
