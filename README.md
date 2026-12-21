# QueryGate

**A read-only SQL Server gateway for OpenCode.** QueryGate is a native Windows desktop app that gives OpenCode controlled, read-only access to SQL Server through a local MCP server.

[![VirusTotal QueryGate.exe](https://badges.cssnr.com/vt/id/e3cc18b738c97379d90d2bc207cb72d0994170918601ad7355c9e39ea4934e7b)](https://www.virustotal.com/gui/file/e3cc18b738c97379d90d2bc207cb72d0994170918601ad7355c9e39ea4934e7b)
[![VirusTotal querygate-backend.exe](https://badges.cssnr.com/vt/id/63e6dc4279245fafcc665e123458613ef60b27b62a99588ea1050d1946ff8e39)](https://www.virustotal.com/gui/file/63e6dc4279245fafcc665e123458613ef60b27b62a99588ea1050d1946ff8e39)

![QueryGate Overview](docs/screenshots/overview.png)

*Overview while MCP is running with one connected client. The screenshot uses the synthetic test fixture; the OpenCode MCP config section is collapsed by default.*

## Features

- **One portable Windows app.** The desktop shell launches and supervises its bundled backend. You do not need Python, a terminal, or a source checkout to run the release.
- **Four read-only MCP tools:** `list_connections`, `list_tables`, `describe_table`, and `query`. Inside OpenCode these are normally namespaced, for example `querygate_query`.
- **Deny-by-default SQL policy.** The backend accepts one recognized T-SQL read statement, recursively allowlists its syntax tree, and rejects writes, side effects, and unknown or ambiguous constructs before execution.
- **Useful schema details.** `describe_table` returns columns with resolved type details (for example `nvarchar(50)`, `nvarchar(max)`, `decimal(12,2)`), primary keys, foreign keys, indexes, and `CHECK` / `DEFAULT` definitions. Raw `sys` and `INFORMATION_SCHEMA` SQL stays blocked; metadata is read through the trusted backend.
- **Live operator overview.** The MCP card shows whether the server is running, the loopback endpoint, the selected connection, and the number of connected clients (clients with an open MCP stream, even if they have not called a tool yet).
- **OpenCode config, generated for you.** While MCP is running, expand **OpenCode MCP config** on Overview to view the ready-to-paste `opencode.json` JSON, then use **Copy JSON**. The endpoint and persistent MCP key survive restarts.
- **Credentials stay out of config files.** Database passwords and the persistent MCP API key are stored in Windows Credential Manager for the current Windows user. Only non-secret connection metadata and the MCP port are written to `%LOCALAPPDATA%\QueryGate\`.
- **Query activity.** The desktop shows completed and rejected calls with bounded SQL previews in **Activity**. SQL previews remain in memory on the desktop and are excluded from logs, diagnostics, MCP Events, and the Overview.

## Requirements

- **Windows x64** with an interactive desktop session.
- **Microsoft ODBC Driver 17 for SQL Server (64-bit)**, installed machine-wide. It is not bundled.
- A reachable **SQL Server** instance and a login with the read permissions you want to expose.
- A SQL Server TLS certificate that chains to a certificate trusted by Windows for the current user or machine, including hostname verification. QueryGate keeps `TrustServerCertificate=no` and does not offer a TLS bypass.

## Download and run (v0.0.2)

Download from the [v0.0.2 release](https://github.com/raducucu82/querygate/releases/tag/v0.0.2) or the [Releases page](https://github.com/raducucu82/querygate/releases). The release asset is **`QueryGate-0.0.2-windows-x64.zip`**; `SHA256SUMS.txt` lists the SHA-256 of the zip and both executables.

1. Extract the whole zip. Keep the `QueryGate\` folder layout: `QueryGate.exe` must stay beside `backend\`.
2. Run `QueryGate.exe`. The window title reaches **`QueryGate - Ready`** when the bundled backend is up.
3. The version is shown in the sidebar and under **Settings → About**.

The executables are currently **unsigned**, so Windows SmartScreen may show a warning for the downloaded zip or executable. Some antivirus engines may also flag fresh unsigned builds heuristically; the badges above link to the current VirusTotal reports for the two v0.0.2 executables.

## Quick start

1. Open **Connections → Add connection**, enter the connection name, host, port, database, username, and password. **Test connection** is optional before **Save connection**.
2. Select the connection you want active. Only one saved connection is active at a time.
3. Open **Overview** and click **Start read-only**. QueryGate reads that profile's password from Windows Credential Manager and starts the MCP server on `http://127.0.0.1:8765/mcp` (the port is configurable in **Settings**).
4. Expand **OpenCode MCP config** and click **Copy JSON**. Paste it into OpenCode's `opencode.json` (or merge the `mcp` object into an existing config). It looks like:

   ```json
   {
     "$schema": "https://opencode.ai/config.json",
     "mcp": {
       "servers": {
         "querygate": {
           "type": "remote",
           "url": "http://127.0.0.1:8765/mcp",
           "oauth": false,
           "headers": {
             "Authorization": "Bearer <persistent MCP API key>"
           }
         }
       }
     }
   }
   ```

5. Keep QueryGate running while OpenCode uses the tools. **Connected clients** on Overview updates as OpenCode opens and closes MCP streams. **Stop MCP** closes access; **Settings → Regenerate API key** rotates the key and invalidates the old one.

The **MCP API key** is a local bearer credential for the loopback MCP endpoint. It is **not** a database credential. Never put the database password in `opencode.json` or anywhere else in OpenCode.

**Start full access…** is intentionally present but unavailable in this release. QueryGate is read-only.

## Security model and current limits

- **Read-only policy is enforced in the backend.** Every query is parsed as T-SQL and checked against a strict allowlist. Only one recognized read statement is accepted; writes, DDL, multiple statements, dangerous clauses/functions, and unknown syntax are rejected. Row limits and truncation are applied, and database errors are sanitized. Metadata tools query a fixed, trusted catalog.
- **Use a least-privilege database login.** For any database you care about, connect with a SQL Server login whose permissions are limited to what you intend to expose. SQL Server's `ApplicationIntent=ReadOnly` is routing intent, not a general write-prevention control, and QueryGate does not rely on it as one.
- **Same-user processes are not isolated.** Windows Credential Manager/DPAPI protects stored passwords and the MCP key at rest from other Windows users and offline access, but not from code running as your Windows user. The OpenCode config intentionally contains the MCP API key. Do not treat the desktop app as a sandbox against hostile local processes.
- **OpenCode permissions are defense in depth.** Use a dedicated OpenCode agent with deny-by-default tool permissions if you want to limit what the agent itself can do. Keep database credentials out of the agent environment and configuration.
- **SQL previews contain submitted SQL.** The Activity page shows a bounded preview (256 UTF-8 bytes, with an ellipsis when truncated) of SQL sent to `query`, including rejected input, so literals in a query may be visible there. Previews stay in desktop memory only and are not persisted or sent through MCP Events.
- **Scope of v0.0.2:** Windows x64 only, SQL Server only, one active saved connection, no installer or code signing, and in-memory activity history. Other database engines, full-access mode, and policy administration are not implemented yet.

See [querygate-design.md](querygate-design.md) for the fuller architecture and threat-model discussion.

## Build from source

Prerequisites on the build machine:

- Windows x64, PowerShell 7 (`pwsh`), and Python 3.13.
- Zig 0.17.0 unpacked at `.tools\zig\0.17.0\zig.exe`. Zig fetches the pinned NanoUI dependency on first build.
- Microsoft ODBC Driver 17 for SQL Server for runtime tests.

From the repository root:

```powershell
py -3.13 -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r backend\requirements.txt
pwsh -NoProfile -File packaging\scripts\build-windows.ps1
```

The build script installs PyInstaller into `.venv`, freezes the backend, builds the Zig desktop in `ReleaseSafe`, checks the bundle for fixture/test leaks, and writes:

- `dist\QueryGate\QueryGate.exe` and its bundled backend, with Windows version metadata and the app icon
- `dist\QueryGate-<version>-windows-x64.zip`
- `dist\SHA256SUMS.txt` with the SHA-256 of the zip and both executables

The app version comes from [`desktop/VERSION`](desktop/VERSION). Keep `desktop/build.zig.zon` in sync; `desktop/app_version.zig` has a test that checks both files match.

Verification scripts and details for the packaged desktop, frozen backend, and UI end-to-end checks are in [packaging/README.md](packaging/README.md). Live database checks require your own SQL Server fixture configuration; no credentials or fixture configuration are included in this repository.

## License

QueryGate is released under the [MIT License](LICENSE). Bundled third-party components keep their own licenses and notices; the packaged folder includes NanoUI's license and third-party notices.
