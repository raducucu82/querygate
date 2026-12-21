# Live E2E checklist — desktop + backend + OpenCode

Date: 2026-12-20 · OpenCode v2.6.6 · herdr (in-pane) · SQL Server 2022 Express fixture `127.0.0.1:11433`

The six-step acceptance path from the Task 5 plan, checked off against the live disposable fixture.

- [x] **Step 1 — Launch the desktop with a live fixture connection.**
  Built `QueryGatePreview.exe` spawns the bundled backend
  (`python.exe -B -m backend.querygate.main --port 8765`) and reaches the `ready`
  handshake; window title shows `QueryGate - Ready`; closing the window reaps the
  child with no orphan. (At the time, the connection-set + `mcp.start` path was
  exercised over the framed-JSON IPC in Step 2's harness because UIAutomation of the
  NanoUI form was assumed impossible. That assumption was **wrong**: see "Saved
  connections + UIA end-to-end" below.)

- [x] **Step 2 — Spawn a temporary OpenCode agent via herdr.**
  `herdr agent start qg-live --kind opencode` in a temp project whose
  `opencode.json` points at `http://127.0.0.1:8765/mcp` with the generated bearer
  token. The agent discovered all four tools (`list_connections`, `list_tables`,
  `describe_table`, `query`), returned the `default` connection, and
  `describe_table sales.Customers` returned `CustomerId` / `Name` / `Region` /
  `CreatedOn`.

- [x] **Step 3 — Exercise a read and a rejected write.**
  `SELECT CustomerId, Name FROM sales.Customers ORDER BY CustomerId` returned the 5
  seeded rows (`Acme North` … `Epsilon Co`). `DELETE FROM sales.Orders` returned
  `POLICY_REJECTED: Only the reviewed T-SQL read subset is allowed.` (sanitized —
  no SQL text, no secrets). `SELECT COUNT(*) AS n FROM sales.Orders` still returned
  `[[7]]` — the write was blocked and the table unchanged.

- [x] **Step 4 — Verify an event push.**
  Three SEP-3415 event types register (`db.connection.changed`, `db.query.completed`,
  `db.query.rejected`). The rejected-write event is delivered with a sanitized
  `{request_id, connection_id, reason_code}` payload (no SQL text, no result rows).
  Verified against the live backend with the FastMCP events client
  (`qg-sdd/e2e_mcp.py`, 16/16); SEP-3415 push/reconnect/dedup against OpenCode was
  proven in the Phase 0 spike.

- [x] **Step 5 — Verify shutdown and cleanup.**
  Desktop window close reaps the backend subprocess with no orphan child. The
  backend's `mcp.stop` + `shutdown` path exits 0 and closes the loopback listener;
  stderr contains no password.

- [x] **Step 6 — Report.**
  Versions observed: OpenCode v2.6.6; FastMCP 4.2.10 / fastmcp-events 4.2.10;
  pyodbc + Microsoft ODBC Driver 17; SQL Server 2022 Express (Docker Linux). No
  database credentials appeared in OpenCode config, HTTP, command lines, env, logs,
  or diagnostics (only the scoped MCP token, as designed).

## Gaps / backlog

- Object-resolution hardening (reject views / synonyms / external tables / computed
  columns / UDF-backed behavior; `list_tables` returns base tables only) — deferred
  by design, tracked in the ledger.
- ~~Desktop connection-entry and "Start read-only" click are not automatable through
  UIAutomation (NanoUI custom render)~~ — corrected 2026-12-21: NanoUI 0.16 exposes
  a full Windows UI Automation tree (buttons with Invoke, edits with Value/SetValue,
  text), and `packaging\scripts\ui-e2e.ps1` drives the connection form end-to-end
  (see the last section). The original claim had not been tested.

## Activity history (Task 3)

Date: 2026-12-21 · Zig 0.17.0 + NanoUI 0.16.0 · SQL Server 2022 Express fixture `127.0.0.1:11433`

The Overview metrics, chart, and recent-activity list are now wired to the live
in-memory `ActivityLog` (`activity_state.zig`) populated from the backend's
sanitized `activity` frames, replacing the hardcoded `overview_state.zig` sample
data. The sample module and its test were deleted; `build.zig.zon` `.paths`
updated. The middle metric is renamed "Rejected" (the feed counts all rejection
reasons, not only policy), and the two stale "sample data" labels are gone.

- [x] **Build + unit tests.** `backend_client_test` (8/8), `activity_state_test`
  (4/4), `connection_test` (1/1) pass; `zig build -Dtarget=x86_64-windows-gnu`
  exits 0.
- [x] **Desktop launch + clean shutdown.** `QueryGatePreview.exe` (launched from
  the repo root) reaches `QueryGate - Ready`, spawns the bundled backend
  (`python.exe -B -m backend.querygate.main --port 8765`), and closing the window
  reaps the child — 0 `python` processes remaining afterward.
- [x] **Activity frames against the live fixture.** Driven the backend over
  framed-JSON IPC + the MCP endpoint: `SELECT CustomerId, Name FROM sales.Customers
  ORDER BY CustomerId` returned the 5 seeded rows and emitted a `completed` frame
  `{at, outcome:"completed", duration_ms:169, row_count:5, truncated:false}`;
  `DELETE FROM sales.Orders` was rejected and emitted a `rejected` frame
  `{at, outcome:"rejected", reason_code:"POLICY_REJECTED", row_count:0}`. Payloads
  are sanitized (no SQL text, result rows, or credentials). These are the exact
  frames the desktop `Client` parses into its `ActivityLog` that the UI now
  renders (12/12 live checks).
- [x] **Restart clears.** The log is in-memory only (a `Client`/`ActivityLog`
  field; no persistence), so a fresh instance starts empty — "No queries yet.",
  zero metrics, zero-height chart bars.
- [x] **UI rendering (now automated through UIAutomation).** Adding the fixture
  connection and clicking "Start read-only" through the custom-drawn NanoUI form is
  driven by `packaging\scripts\ui-e2e.ps1` (texts, buttons with Invoke, edits with
  Value/SetValue). It verified that Overview's live feed renders `Completed` and
  `Rejected by policy` rows (`0s ago`, `{d} ms · {d} rows`) and the metrics advance
  after an MCP query and rejected write. Chart bar heights remain a visual check
  (bars are divs, not UIA-readable values). See also the saved-connections section
  below and the Settings/MCP API key/OpenCode config extension
  (112/112 live checks as of the latest run).

## Packaging (Windows x64 bundle)

Date: 2026-12-21 · PowerShell 7.6.11 · Python 3.13.17 · Zig 0.17.0 + NanoUI 0.16.0

`packaging\scripts\verify-package.ps1` copies `dist\QueryGate\` to a fresh temp
folder outside the repo, launches `QueryGate.exe` from there, and checks launch +
child identity + clean close. Observed output (all PASS, exit 0):

```text
staging dir: <temp>\qg-verify-<id>\QueryGate
PASS desktop reaches "QueryGate - Ready" title
PASS child is the staged sidecar (querygate-backend.exe under the temp stage)
PASS desktop exited after CloseMainWindow
PASS desktop exit code 0
PASS no orphan querygate-backend process after exit

5/5 checks passed
```

- Window title reached `QueryGate - Ready`; child `ExecutablePath` equals the staged
  `<stage>\QueryGate\backend\querygate-backend.exe` (not a repo `.venv` python).
- Window close reaped the child; exit code 0; no orphan `querygate-backend` process;
  temp staging dir removed after the run.
- Frozen-sidecar smoke (`packaging\scripts\smoke-sidecar.py`) is 12/12 — see the
  `packaging\README.md` verify section.

## Saved connections + Windows Credential Manager + UIA end-to-end (2026-12-21)

Owner-approved persistence: each saved profile's non-secret fields (`id`, `name`,
`host`, `port`, `database`, `username`) and the selected profile id live in
`%LOCALAPPDATA%\QueryGate\connections.json`; each password lives in the current
user's Windows Credential Manager as a generic credential
`QueryGate/connection/<profile-id>` (written/read/deleted only by the desktop
process via `advapi32`). The password is fetched lazily when **Start read-only**
(or an edit's **Test connection** with a blank password) needs it; it is never in
the JSON, logs, argv, env, or diagnostics. Residual risk: per-user Credential
Manager/DPAPI does not protect against same-user processes.

Verification (observed 2026-12-21, Windows PowerShell 5.1 UIAutomationClient,
packaged `dist\QueryGate` staged to temp, live fixture `127.0.0.1:11433`):

- Zig unit tests: `connection_store_test` 7/7, `credential_vault_test` 5/5
  (real Credential Manager round-trips under throwaway targets, deleted),
  `settings_store_test` 3/3, `mcp_key_test` 3/3, `json_highlight_test` 2/2,
  `json_display_test` 2/2, `backend_client_test` 13/13, `connection_test` 1/1,
  `activity_state_test` 4/4, `app_version_test` 2/2.
- Python backend tests: `unittest discover -s backend/tests` 55/55 (includes
  `mcp.start` supplied token/port, invalid token/port rejection, and existing
  fallback tests).
- Frozen sidecar smoke: `smoke-sidecar.py` 12/12 (now asserts `mcp.start` uses a
  supplied API key + port, queries on that port, and clean exit).
- `verify-package.ps1`: 5/5 (temp staged launch, ready title, sidecar child, clean
  close, no orphan).
- `powershell.exe -NoProfile -ExecutionPolicy Bypass -File packaging\scripts\ui-e2e.ps1`
  → **127/127 checks passed**, exit 0. Covers: the sidebar shows
  `QueryGate v0.0.1` and Settings has the matching About card; UIA tree exposes edits (Value) and
  buttons (Invoke); Settings prefills port 8765, displays the generated 43-char
  persistent MCP API key stored at `QueryGate/mcp/api-key`, and does not write
  settings.json yet; Add → Test connection → Save; metadata contains no password;
  credential vault entry exists; Overview shows the selected connection; Start
  read-only lazily loads the connection password and starts MCP; Overview starts
  with the **OpenCode MCP config** section collapsed; its disclosure toggle reveals
  the syntax-highlighted selectable JSON as an indented, wrapped multiline block
  (checked by the rendered Text element's height >= 180 px, not just the raw UIA
  string; `$schema`, `mcp.servers.querygate`, `type: remote`, `oauth: false`, URL
  `http://127.0.0.1:8765/mcp`, persistent key, `Authorization: Bearer` line, no DB
  password) and hides/re-expands it on toggle; **Copy JSON** puts the same config
  on the clipboard; MCP query returns `rows == [[7]]` and a `DELETE` is
  `POLICY_REJECTED`; Overview recent activity shows `Completed` + `Rejected by
  policy` rows and metrics advance (asserted after Stop MCP collapses the tall
  config block); config JSON is hidden on stop and the same key persists across
  stop/start; **Save port** stops MCP, writes `settings.json` (port only, never the
  key), serves MCP on the new port, config JSON updates its URL; **Regenerate API
  key** confirms first, issues a different key, stops MCP, new key works, and the
  previous key is rejected with 401; restore port 8765; second profile; Select;
  Edit prefilled, blank password keeps the vault password (Test + Save), rename;
  selection switch while running stops MCP; secondary profile's vault password
  works; close/relaunch restores profiles + selection and Start read-only works;
  restart restores saved port and persistent MCP key (same config JSON); Delete
  removes both list entry and vault entry; empty state; clean close exit 0 and no
  staged orphan process. The script backs up/restores `connections.json`,
  `settings.json`, the existing MCP API key, and the clipboard in memory.
- Persistent MCP API key is stored only in Credential Manager
  (`QueryGate/mcp/api-key`), never in `settings.json`/`connections.json`; the port
  lives in `%LOCALAPPDATA%\QueryGate\settings.json`; the desktop passes `{port,
  token}` in `mcp.start` params and the backend validates them. The key is a local
  MCP bearer credential, not a database credential; the same per-user Credential
  Manager residual risk applies. The OpenCode config JSON (with the key) is
  intentionally shown/copyable only while MCP runs; this clipboard exception never
  applies to database passwords.
- **Real bug found and fixed by this test:** `PasswordInput.field` had been given
  `.filter = maskCharacter`, which replaced every typed/set password character
  with `*` when stored in the buffer (NanoUI's `.password = true` already masks
  display). The earlier "manual UI" step had never been exercised, so the form
  could not authenticate before this fix. Also fixed a dialog-pending bug where
  the delete confirmation closed before acting (pending profile id was freed on
  every open-dialog frame).
- **Second real bug found and fixed (config JSON rendering):** the Overview config
  was one long line with a dead horizontal scrollbar. NanoUI 0.16 only breaks text
  lines when `TextStyle.wrap` is set, and its `scroll_x` bar is paint-only (no drag
  hit-testing), so dragging it can never scroll. The card now renders the JSON with
  `wrap = true` as 15 indented lines with no horizontal scrollbar; display
  indentation uses NBSP via `desktop/json_display.zig` (NanoUI's wrapped text trims
  ordinary leading spaces after a newline), while **Copy JSON** still copies the
  plain-space JSON. Verified visually in the packaged app and by the new 112th E2E
  check (rendered Text element height). The expanded block pushes the activity
  panels below the fold on Overview; the page scrolls vertically.
- The earlier "NanoUI form is not UIAutomation-scriptable" notes are retracted:
  NanoUI 0.16 exposes control types, names, Value/Invoke/Text patterns, so the
  custom-drawn form and list are drivable through UIAutomation.
