# QueryGate packaging (Windows x64 bundle)

## What the bundle is

`dist\QueryGate\` is a single self-contained, launchable folder for Windows x64:

- `QueryGate.exe` — the Zig/NanoUI desktop shell.
- `NanoUI-LICENSE.txt`, `NanoUI-THIRD_PARTY_NOTICES.md` — NanoUI licensing/attribution.
- `backend\querygate-backend.exe` — the frozen Python backend sidecar (PyInstaller
  onedir).
- `backend\_internal\` — the sidecar's bundled Python runtime, native modules
  (`pyodbc`, `cryptography`, `websockets`, …), and package metadata.

`dist\QueryGate-<version>-windows-x64.zip` (for example
`dist\QueryGate-0.0.2-windows-x64.zip`) is a zip of that folder. The version comes
from `desktop\VERSION`, which is also embedded in the desktop UI and both EXEs'
Windows version resources. `dist\SHA256SUMS.txt` lists the SHA-256 of that zip and
of the two executables.

Target layout: extract/copy the whole folder so `QueryGate.exe` stays beside
`backend\` (the zip contains a top-level `QueryGate\` folder). Moving the exe alone
breaks sidecar resolution.

No Python installation and no copy of the repo are required to run the bundle: the
desktop resolves the sidecar at `<exe_dir>\backend\querygate-backend.exe`, spawns it
with `--port <saved MCP port>` (default 8765), and updates the window title to
`QueryGate - Ready` once the sidecar emits its `ready` frame.

## Saved connections, MCP settings and password storage

The **Connections** page lists saved SQL Server connection profiles (name shown
with `host:port / database` and username). Each row has **Select**, **Edit**, and
**Delete**; **Add connection** opens a form for a new profile.

- **Non-secret metadata** (profile id, name, host, port, database, username, and
  the selected profile id) is stored in `%LOCALAPPDATA%\QueryGate\connections.json`.
  It is written atomically and never contains a password.
- **Passwords** are stored in the current Windows user's **Credential Manager** as
  a generic credential per profile: target `QueryGate/connection/<profile-id>`,
  username = SQL username. Only the desktop process reads/writes/deletes this
  entry. The password is handed to the backend only inside the framed-JSON
  `connection.test` / `connection.set` params over the inherited pipe.
- The password is fetched lazily: **Start read-only** on Overview reads the selected
  profile's vault entry and configures/starts the backend. Editing a profile with
  the password field left blank keeps the stored password; typing a new one
  replaces it. **Delete** removes both the JSON entry and the vault entry.
- Only one saved profile is active/selected at a time. Switching the selection
  while the read-only MCP server is running stops MCP (click **Start read-only**
  again). MCP still exposes the active connection to agents as `default`.
- Threat model: per-user Credential Manager (DPAPI-protected) protects the password
  at rest across Windows users and offline disk access, **not** against same-user
  processes (same-user code can call `CredRead`). Recorded as an accepted residual
  risk in `querygate-design.md` §8 and `AGENTS.md`.

### Settings: MCP port and persistent MCP API key

- **MCP server port** (default 8765, `1–65535`): non-secret, persisted atomically in
  `%LOCALAPPDATA%\QueryGate\settings.json` (`{"v":1,"mcp_port":8765}`). **Save port**
  stops a running MCP server so the next **Start read-only** binds the new loopback
  port; port-in-use is reported at start.
- **MCP API key**: one persistent 43-character URL-safe random key generated on first
  run, stored in Windows Credential Manager as generic credential
  `QueryGate/mcp/api-key` (username `querygate`). It is a local MCP bearer
  credential — **not a database credential** — and is never written to
  `settings.json`, `connections.json`, logs, argv, or environment variables. Only the
  desktop reads/writes it and passes it to the backend inside `mcp.start` params
  (`port` + `token`); the backend validates both. The same per-user Credential
  Manager residual risk applies.
- **Settings** shows the key as selectable monospaced text with **Copy key** and
  **Regenerate API key**. Regenerating asks for confirmation, stops a running MCP
  server, writes a new key, and makes the old key fail with 401.
- **Overview — OpenCode MCP config**: only while MCP is running, the MCP card shows a
  collapsed **OpenCode MCP config** row (chevron toggle, animated open/close; reset
  to collapsed when MCP starts). Expanding it reveals a dark syntax-highlighted,
  selectable JSON block rendered as **indented, wrapped multiline** text (keys
  amber, strings green; all lines visible, long lines wrap and there is no
  horizontal scrollbar) with a **Copy JSON** button that copies the same config and
  briefly shows “Copied”:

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

  The URL uses the saved port and the key is the persistent MCP key, so OpenCode
  config stays valid across MCP stop/start and app restarts; update it only after
  changing the port or regenerating the key. The section is collapsed by default and
  hidden when MCP is stopped; the **Copy JSON** button is inside the expanded section.
  Copying this config/key to the clipboard is the one clipboard exception, and applies
  only to the MCP API key, never to database passwords.

## How to build

```powershell
pwsh -NoProfile -File packaging\scripts\build-windows.ps1
```

Prerequisites:

- Project `.venv` with `backend/requirements.txt` installed (if absent: `py -3.13 -m
  venv .venv`, then `.\.venv\Scripts\python.exe -m pip install -r
  backend\requirements.txt`).
- PyInstaller, installed by the script from `packaging/requirements.txt`
  (`pyinstaller==6.22.3`).
- Zig toolchain at `.tools\zig\0.17.0\zig.exe` (the script sets the Zig cache
  directories itself).

The script reads the app version from `desktop\VERSION`, generates the backend
PyInstaller version resource from `packaging\pyinstaller\version_info.tmpl.txt`,
freezes the sidecar (PyInstaller onedir + console, `--noupx`, with
`desktop\win\querygate.ico`), builds the desktop (`x86_64-windows-gnu`,
ReleaseSafe, embedding `desktop\win\querygate.rc`: icon, manifest, and
`VERSIONINFO`), copies both into `dist\QueryGate\`, verifies the metadata on both
EXEs, runs a leak guard (no `fixture_config.json`, no `tests` dir may ship), and
writes the versioned zip plus `dist\SHA256SUMS.txt`. The version is embedded in
the sidebar and **Settings → About**; keep `desktop\build.zig.zon`'s version in
sync (covered by `app_version.zig` tests).

The executables are still unsigned: Windows SmartScreen may warn on first
download, and metadata/icon resources do not replace code signing. Upload both
EXEs individually to VirusTotal when checking a release; VirusTotal does not
unpack this multi-file zip for scanning. Use `SHA256SUMS.txt` to verify the zip
and the extracted executables:

```powershell
Get-FileHash -Algorithm SHA256 .\QueryGate-<version>-windows-x64.zip
Get-Content .\SHA256SUMS.txt
```

## How to verify

- **Frozen sidecar** (IPC + MCP against the disposable SQL Server fixture):

  ```powershell
  .\.venv\Scripts\python.exe packaging\scripts\smoke-sidecar.py
  ```

  The 12 checks require `backend/tests/fixture_config.json` and a running
  disposable SQL Server fixture: ready frame, `connection.test` / `connection.set`,
  `mcp.start` using a supplied API key/port, a real read, a rejected write
  (`POLICY_REJECTED`, no SQL text), sanitized activity frames, and clean `shutdown`
  exit 0. If the fixture config is absent the script prints `SKIP ...` and exits 0
  with zero checks run — that is a skip, not a verification pass.

- **Packaged desktop launch/close from outside the repo**:

  ```powershell
  pwsh -NoProfile -File packaging\scripts\verify-package.ps1
  ```

  Copies `dist\QueryGate\` to a fresh temp folder outside the repo, launches
  `QueryGate.exe` from there, and asserts: the window reaches
  `QueryGate - Ready`; the direct child process is the staged sidecar; the window
  closes with exit code 0; and no orphan sidecar process remains under the staging
  dir. Exit 0 = pass. This script needs an interactive desktop session: it waits
  for a real window title and calls `CloseMainWindow()` to close it. It verifies
  `dist\QueryGate\`, not the zip: when handing over the zip, extract it once and
  launch `QueryGate\QueryGate.exe` from the extracted folder.

- **Full UI end-to-end through Windows UI Automation** (form + saved connections +
  vault + MCP + restart):

  ```powershell
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File packaging\scripts\ui-e2e.ps1
  ```

  Run with QueryGate closed, Windows PowerShell 5.1 (for UIAutomationClient), a
  built `dist\QueryGate`, `.venv` (for `ui-mcp-driver.py`), and the disposable
  fixture running with `backend/tests/fixture_config.json` present. It stages the
  bundle to a temp dir, temporarily moves any existing `connections.json` and
  `settings.json` aside, backs up the existing MCP API key and clipboard in memory,
  and restores all of them in `finally`. It creates/deletes only synthetic E2E
  profiles and their vault entries and never prints the database password or any MCP
  API key. It checks the sidebar version (`QueryGate v<desktop\VERSION>`) and the
  **Settings → About** version card; it checks UIA edits (ValuePattern) and buttons
  (InvokePattern); Settings shows the generated 43-character persistent key stored in
  Credential Manager and the default port without writing settings.json yet; Add →
  Test connection → Save; metadata has no password; vault entry exists; Overview
  shows the selected connection; Start read-only lazily reads the vault password and
  runs MCP; Overview shows the OpenCode config JSON collapsed by default with a
  collapse toggle that hides and re-expands it; expanding reveals the
  syntax-highlighted config JSON as a rendered multiline block (element height, not
  one line) with schema, remote/no-OAuth, URL, persistent key, Authorization Bearer
  line, no DB password; Copy JSON puts the same config on the clipboard, and the block disappears when
  stopped; Overview renders successful and rejected metadata and SQL calls while
  MCP is running. The status card counts open MCP notification streams, including
  idle clients, and decrements on graceful disconnect or abrupt client exit.
  Settings **Save port** stops MCP, persists `settings.json` (without the
  key), serves MCP on the new port, and can restore 8765; **Regenerate API key** asks
  for confirmation, issues a different key, stops MCP, makes the old key fail with
  401, and works after restart; second profile, Select, Edit with blank password,
  rename; selection switch stops MCP; restart restores profiles, selection, port,
  and persistent key; Delete removes metadata + vault entry; clean close exit 0 and
  no orphan. Needs an interactive desktop session; absence of `fixture_config.json`
  prints `SKIP ...` and exits 0 with zero checks (not a pass). `ui-mcp-driver.py` is
  its sanitized MCP helper (also tests a rejected old key).

## How to run

1. Double-click `dist\QueryGate\QueryGate.exe`. The app opens on **Overview**;
   click **Connections** in the sidebar.
2. Click **Add connection**, enter a connection name, host / port / database /
   username / password, click **Test connection**, confirm **"Connection test
   passed."**, then **Save connection** (saves the profile to `connections.json`
   and the password to Windows Credential Manager; Save itself does not require a
   passing test).
3. The saved connection appears in the list with **Select**, **Edit**, and
   **Delete** buttons. Select the connection you want active; go to **Overview**
   (it shows the selected connection) and click **Start read-only**. The password
   is read from Windows Credential Manager then.
4. On **Overview**, click **Start read-only**. The MCP card then shows a collapsed
   **OpenCode MCP config** row; click it to expand the JSON and use **Copy JSON**.
   Paste that config into
   your OpenCode `opencode.json` (or merge the `mcp` object); the key is a persistent
   MCP API key, not a database credential. Stop/start MCP or restart QueryGate keeps
   the same URL and key. To change the endpoint or rotate the key, use **Settings**
   → **Save port** / **Regenerate API key** and paste the updated config into
   OpenCode.

Dev mode is unaffected: `QueryGatePreview.exe` from the repo root (built with
`.venv`) still spawns the backend as `python.exe -B -m backend.querygate.main
--port <saved MCP port>` and uses the same saved-connections store, settings file,
and vault.

## Target-machine prerequisites

- Windows x64.
- **Microsoft ODBC Driver 17 for SQL Server** (64-bit) installed machine-wide (it
  cannot be bundled with the app).
- A SQL Server TLS certificate chain trusted by the machine or current-user store —
  the adapter keeps `TrustServerCertificate=no` (strict TLS; no bypass).

## Not included / known limits

- No MSI installer, no code signing, and only Windows x64 (no other OSes). Both
  EXEs carry version metadata and the app icon; they remain unsigned.
- SQL Server is the only supported database engine.
- Activity history is in-memory per instance (clears on restart).
- One saved connection is active at a time (switching selection stops MCP).
- Deny-by-default read-only SQL policy (writes and side effects are rejected).
- The database password is protected at rest by Windows Credential Manager only
  against other users/offline access, not against same-user processes. The persistent
  MCP API key is stored the same way; it is intentionally displayed/copyable for
  OpenCode configuration and is not a database credential.
- The OpenCode config card and its copy button are driven by `ui-e2e.ps1` through
  UI Automation; the chart-bar pixel heights have no UIA value and remain a visual
  check.
