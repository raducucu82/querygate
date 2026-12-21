# QueryGate — Development design and handoff

**Status:** Proposed architecture / implementation brief  
**Project:** `querygate`  
**Working description:** A local desktop database gateway enabling AI agents to run controlled, read-only SQL against existing databases.  
**Version of this brief:** 2026-12-20

> Read this document before implementation. Preserve the security invariants, confirm the open decisions with the owner, and use a disposable test database throughout development. Do not connect to production or ask an AI agent to handle real database passwords during development.

## 1. Context and goals

The owner has an existing database login that can read **and write**, but does not have the administrative privileges needed to create a dedicated read-only database account. Creating additional host OS accounts is also out of scope. Everything that QueryGate deploys must run locally on the same machine as the AI agent.

The initial AI client is **OpenCode**. The project should give OpenCode useful, general-purpose read-only SQL capabilities without passing database credentials or offering a write-capable tool. A native desktop app should start the MCP backend automatically. The operator must be able to manage connections and monitor activity. The architecture must accommodate more database engines, especially **ClickHouse** in the future, and support **MCP Events** for agent-side event-driven workflows.

### Requirements

- Local-only deployment; no external gateway, hosted service, or new local/database user accounts required.
- Run a standalone, loopback-only MCP server over **Streamable HTTP**, independently of the OpenCode process.
- Accept read-only SQL through a restrictive, dialect-aware AST policy; enforce database-native read-only restrictions when available.
- Keep database credentials out of OpenCode's environment, configuration, tool schemas, inputs, outputs, and logs.
- Provide discoverable tools for connection/table discovery, schema inspection, and querying.
- Implement the actual **MCP Events extension (SEP-3415)**, including server push compatible with OpenCode's event-triggered automations; do not confuse this with ordinary notifications or the older SSE transport.
- Operate as one launchable desktop application. The operator must not start a separate backend or install Python manually.
- Use **Zig + NanoUI** for the native desktop UI and process supervision, and a bundled **Python** backend for SQL parsing, drivers, MCP, and security policy.
- Provide a shared database adapter abstraction and future ClickHouse support.
- Start with an explicit deny-by-default posture. No write mode, arbitrary shell execution, SQL pass-through, or agent-controlled policy exceptions.

### Non-goals

- Replacing database authentication or granting an agent the owner's full privileges.
- Claiming that an AST parser, a transaction flag, or same-user process separation is a mathematically complete security boundary.
- Recreating a full SQL IDE in the first version.
- Building all possible database adapters before the first target database is confirmed.
- Cloud hosting, public network exposure, or additional host user accounts.

## 2. Important threat model and limitations

**The database login remains read/write.** QueryGate is therefore a trusted broker, not a replacement for database-enforced least privilege. Its own code, parser, database drivers, dependency chain, host OS, and the database engine have to be trusted and kept patched. The design must never describe this architecture as bulletproof for arbitrary SQL.

Treat every agent-generated tool argument and every SQL string as untrusted. Also treat result data, metadata, database errors, query comments, and incoming events as untrusted data that may contain prompt injection or sensitive information. Protect the database against accidental actions, malicious model-generated requests, and ordinary attempts to bypass the SQL validator. Minimize availability risks (expensive scans, locks, excessive sessions) and sensitive-data exposure as well as preventing mutations.

A separate process running under the *same* OS account is not a robust boundary against arbitrary code execution by other processes under that account. File permissions alone, a hidden file, encrypted secrets accessible to the same identity, loopback HTTP, and credential storage in process memory cannot provide that guarantee. An unrestricted OpenCode shell might inspect the backend, read or modify its files, or bypass it entirely.

Use layers:

1. Do not provide database credentials to OpenCode at all.
2. Restrict its tool capabilities with a deny-by-default policy.
3. Where the owner can use it without creating more accounts, sandbox **OpenCode** with an appropriate OS mechanism (e.g. configured Linux namespaces/Bubblewrap or a rootless container, subject to host prerequisites). Restrict filesystem, process inspection, IPC, and network authority, not just file access. Do not mount backend files, secrets, host home directories, privileged runtime sockets, or unrestricted host networking into the sandbox.
4. Restrict the QueryGate MCP protocol to immutable, explicit read operations and authenticate callers locally.
5. Enforce database-specific read-only protections at execution time in addition to AST validation.

If OS-level isolation is unavailable and OpenCode needs arbitrary shell/filesystem access, reliable credential confidentiality against same-user arbitrary code is **not achievable under the stated constraints**. Report this to the operator; never imply that the application alone can guarantee it. If production isolation is mandatory, prefer a database-admin-provided read-only login or replica, or an independently refreshed local snapshot that the agent cannot use to reach production. These are possible alternatives, not assumed capabilities.

## 3. Architecture

```mermaid
flowchart TD
  U[Operator launches QueryGate] --> UI[Zig + NanoUI desktop app / supervisor]
  UI <-->|Inherited private pipes: framed JSON| BE[Bundled Python backend]
  OC[OpenCode; no DB credentials] <-->|Loopback HTTP: MCP tools and event streams| MCP[FastMCP endpoint]
  MCP --> BE
  BE --> P[Shared deny-by-default SQL security engine]
  P --> A[Database adapter interface]
  A --> DB1[Initial database engine]
  A --> DB2[Future ClickHouse adapter]
  BE --> L[Local audit store; no credentials]
```

The operator sees one application. It contains two processes:

- **Desktop executable:** Zig, using `justrach/nanoui` native GPU/CPU-rendered widgets. It supervises the backend, provides administration and status views, and implements the local IPC client.
- **Backend executable:** a self-contained Python application, bundled with its interpreter and pinned dependencies. It owns database credentials, connection pools, SQL policies, query execution, audit logs, MCP tools, and MCP event publication.

Do not implement SQL security twice (once in the UI and again in the MCP). Every operation that reaches a database, including future UI query functionality, must route through the same trusted engine. The UI can display validation feedback but is not the enforcement layer.

### Interfaces and network exposure

| Interface | Consumer | Protocol | Scope |
|---|---|---|---|
| `http://127.0.0.1:8765/mcp` (proposed default; configurable) | OpenCode | MCP Streamable HTTP | Read-only discovery/query tools and event subscriptions |
| Inherited anonymous pipes / OS-level equivalent | Desktop supervisor only | Framed UTF-8 JSON | Connection management, status, operator policy, startup/shutdown |
| Database connection | Backend only | Native database driver; TLS where supported | Access only to operator-configured targets |
| Local audit store | Backend only | SQLite or equivalent local storage | Sanitized local records, not an exposed SQL endpoint |

Bind only to loopback; never bind to `0.0.0.0` by default. Verify Host/Origin as applicable to protect localhost services from browser/DNS-rebinding requests. Authenticate the MCP connection with a scoped local token or comparable mechanism; this token is not a DB password and never gives admin access. Do not expose administrative RPC methods via MCP or HTTP routes. No arbitrary URL/destination, raw DSN, connection options, arbitrary file access, or shell capability in agent-visible tools. Disable debug endpoints and sanitize errors. Protect IPC handles from inheritance by unrelated processes.

### Why not a web frontend or all Zig?

A NanoUI desktop app avoids a browser frontend, Electron, and a separate frontend runtime. The Python backend retains mature SQL AST parsing, database drivers, and MCP Events support. An all-Zig backend or embedding CPython directly into Zig would increase protocol, dependency, and crash-handling work. A subprocess is the preferred initial solution. Node.js/TypeScript with the official MCP SDK is a viable alternative but would require validating parser coverage for each target dialect; SQLGlot is the preferred starting point here.

## 4. Technology choices

| Component | Proposed technology |
|---|---|
| Native UI | Zig + [NanoUI](https://github.com/justrach/nanoui) |
| Backend and adapters | Python; type annotations, async where supported |
| MCP server | [FastMCP](https://gofastmcp.com/) |
| MCP Events | `fastmcp-events`, installed with `fastmcp[events]` |
| Parsing | [SQLGlot](https://github.com/tobymao/sqlglot), exact database dialect |
| Input schemas | Pydantic |
| Database drivers | Engine-specific maintained drivers (initial engine TBD), `clickhouse-connect` for future ClickHouse |
| Local data | SQLite for non-secret configuration and audit metadata |
| UI/backend IPC | Length-framed JSON or a bounded JSON-lines protocol; strict schemas |
| Python dependencies | `uv`, lockfile, pinned versions |
| Python tests | pytest, Hypothesis, disposable database integration tests |
| Desktop tests | Zig unit tests, NanoUI widget/offscreen tests |
| Packaging | PyInstaller `--onedir` backend; platform-specific desktop installer or portable package |

Versions: Verify current dependencies at implementation time and pin exact compatible versions. The documentation reviewed in the design discussion identifies experimental MCP Events support in FastMCP and the TypeScript SDK. The official MCP protocol revision associated with current Events implementations is `2026-07-28`. OpenCode v2.4 introduced event-triggered automations with push delivery. These are documented capabilities, not an end-to-end compatibility test. Prove a working subscription against the user's installed OpenCode before relying on Events. NanoUI is also evolving rapidly; check the chosen release's target-platform requirements and pin the corresponding Zig toolchain.

## 5. Backend and SQL security policy

### 5.1 Query execution pipeline (mandatory)

1. Authenticate request and enforce its connection/table/function policy. Resolve a fixed, configured connection ID on the server. Never accept a DSN, username, password, URL, driver flags, or session settings from an agent.
2. Bound input length, parsing duration, nesting depth, and request frequency.
3. Parse using the exact database dialect and version-compatible grammar. Require **one** recognized statement and reject parsing errors, partial parses, generic/unhandled nodes, and multiple statements.
4. Recursively validate every AST node. Permit only explicitly supported read-only constructs; reject unsafe functions, nested mutations, dangerous clauses, external access, and any unrecognized node. Resolve table and schema references against an allowlist; validate approved function identities and account for views, operators, casts, user-defined routines, extensions, and implicit side effects. Keep dialect-specific policies distinct.
5. Generate a controlled representation of validated SQL (where the parser/dialect can safely round-trip it), validate the generated form again for the supported subset, and execute exactly the validated representation rather than an unvalidated original or a separate concatenated fragment. Reject any ambiguous or unsupported rewrite. Disable driver multi-statement execution where available. Treat parser/database grammar differences as a risk requiring tests; regeneration is not proof of safety.
6. Obtain a clean, restricted connection from the configured adapter and establish native read-only transaction/session restrictions before any agent-generated statement. The trusted adapter alone owns transaction setup, cancellation and teardown. Do not accept agent-supplied setting or transaction-control commands.
7. Apply server-side statement, lock, memory, scan and connection limits where supported, with local timeouts and result-stream caps as additional safeguards. Return paginated/bounded results; a row limit does not bound query cost.
8. Execute only through the adapter's read-only method. Cancel appropriately on timeout; always roll back/clean up a transaction or discard a suspect pooled connection. Do not rely on rollback alone (not all side effects or DDL are transactional).
9. Redact database errors and secrets, return structured bounded output, write sanitized audit metadata, and publish authorized event payloads. Treat data values as data, never as instructions.

### 5.2 Initial allowlist and explicit blocks

Allow only a reviewed subset: ordinary `SELECT`, approved literals and operators, JOINs, grouping/aggregates, ordering, limits, safe subqueries, unions and read-only CTEs. Each function, table source, hint, clause, and dialect-specific feature must be intentionally approved. Expand after tests. Use trusted metadata tools for schema introspection instead of allowing arbitrary `SHOW`, `PRAGMA`, `DESCRIBE`, or system SQL initially.

Reject at minimum:

- All INSERT/UPDATE/DELETE/MERGE, DDL, TRUNCATE, DCL, maintenance or administrative commands, including nested data-modifying CTEs.
- Multiple statements, script execution, prepared/dynamic SQL, stored procedure calls, unsafe or unapproved routines, macros and UDFs.
- SELECT INTO/new-table/file-output constructs, COPY/LOAD, locking reads such as `FOR UPDATE`, advisory locking, sequence-changing operations, or other known side effects.
- Transaction controls (`BEGIN`, `COMMIT`, `ROLLBACK`, `SAVEPOINT`), `SET`/`RESET`, role changes, session/profile/setting overrides, query-level settings, and optimizer hints not explicitly supported.
- External file, filesystem, HTTP/network, remote database, table-valued or executable functions unless individually audited and explicitly designed into a safe policy. Start with none of these external capabilities.
- `EXPLAIN ANALYZE` or other wrappers that may execute a statement; expose a separate verified inspection tool if required later.
- Unknown AST nodes, unparsed syntax, unexpected dialect-specific extensions, and statements the parser cannot faithfully represent. Comments containing directives/hints should be rejected or handled explicitly.

Do not implement the validator with `startswith("SELECT")`, regular-expression blacklists, or string replacement as the security mechanism. SQLGlot parsing is a foundation, not a complete security product. Test exact driver/server versions and use fail-closed AST visitors. Bound potentially expensive parser operations. No `allow unsafe` flag for agent requests.

### 5.3 Native read-only mechanisms (adapter-dependent)

| Engine | Candidate extra restriction | Caveat |
|---|---|---|
| PostgreSQL | Trusted `BEGIN READ ONLY`, clean transaction and rollback, strict statement/lock limits | Read-only transactions have exceptions and are not an account-level restriction; functions/extensions and other side effects matter. |
| MySQL | Trusted `START TRANSACTION READ ONLY` | Temporary table changes can still occur; block unsafe commands/functions and use adapter-specific safeguards. |
| SQL Server | Strict gateway policy; genuinely read-only replica or appropriate permissions if available | `ApplicationIntent=ReadOnly` is routing intent, not a general write-prevention mechanism; do not claim a true read-only transaction. |
| SQLite | Open a fixed database file with read-only flags (`mode=ro`); restrict attach/extensions and isolate the file path | Agent must lack direct filesystem access to writable production DB files. |
| ClickHouse | Enforce `readonly=1` from trusted driver/request configuration, block settings overrides and non-approved constructs; apply resource caps | Read-only enforcement depends on server version, settings constraints, profiles, and engine behavior. Check and test exact configuration; do not allow any silent fallback to unrestricted queries. |

The first engine must be confirmed by the operator. Do not assume PostgreSQL or invent credentials. The backend must report whether the native enforcement mechanism was actually established. An adapter that cannot implement an expected protection or does not recognize its target configuration must fail closed; for engines without native enforcement, clearly communicate the residual risk and require an operator decision before live use.

### 5.4 Database adapter interface

Suggested conceptual contract (illustrative, not final Python API):

```python
class DatabaseAdapter(Protocol):
    dialect: str

    async def connect(self, configured_connection): ...
    async def list_tables(self, scope): ...
    async def describe_table(self, table_ref): ...
    def validate_query(self, sql, policy): ...
    async def execute_readonly(self, validated_query, limits): ...
    async def disconnect(self): ...
```

A `ValidatedQuery` should be an internal artifact tied to the selected adapter, policy, and execution context; no agent-controlled bypass or direct driver operation. Use trusted parameter binding for values and validated identifiers for generated metadata queries. New adapters must pass the same contract tests and their own dialect-specific security tests before enabling them.

### 5.5 Future ClickHouse adapter

- Implement against the maintained `clickhouse-connect` driver and SQLGlot's ClickHouse dialect (`read="clickhouse"`).
- Set and verify read-only restrictions from trusted connection/request code. Reject agent settings/profile overrides, unsupported table functions (`url()`, `file()`, `remote()` and analogous external capabilities), system operations, and unreviewed features. Review `allow_ddl` as an extra protection where applicable.
- Enforce resource settings for execution time, memory, rows/bytes read and returned, and concurrency; use streaming query results and cancel safely on limit or timeout.
- ClickHouse read-only behavior has version- and configuration-dependent limitations. Test on a disposable instance of the exact supported version; check settings constraints and relevant security/bug-fix release notes. Do not advertise safe live access merely because a driver was connected.
- Keep ClickHouse types (e.g. `UInt64`, decimals, dates, nullable and array values) correctly serialized. Avoid lossy numeric conversions in JSON/UI.

## 6. MCP contract

### Tools (proposed initial interface)

| Tool | Input | Output |
|---|---|---|
| `list_connections` | none | Only agent-visible connection IDs, display names, dialects, and availability |
| `list_tables` | `connection_id`, optional allowed schema, bounded pagination | Approved table/view names and basic metadata |
| `describe_table` | `connection_id`, approved table identifier | Column names/types (length/precision resolved, e.g. `nvarchar(50)`, `decimal(12,2)`) and permitted metadata |
| `query` | `connection_id`, SQL string, optional bounded row limit | Columns, rows, truncation status, request ID, elapsed time |

Use strict request schemas, reject unknown fields, and clamp any agent-selected limit to operator-controlled maxima. Tool names exposed to OpenCode will normally be namespaced by the MCP server name, e.g. `querygate_query`. Confirm actual names in the installed OpenCode version. Never expose a password getter, command execution, raw connection, arbitrary SQL execute method, policy management, or bypass tool.

Return safe error codes (e.g. `POLICY_REJECTED`, `UNSUPPORTED_SYNTAX`, `CONNECTION_UNAVAILABLE`, `READONLY_NOT_ENFORCED`, `QUERY_TIMEOUT`, `RESULT_LIMIT`) with useful, sanitized messages. Do not return stack traces, DSNs, credentials, or raw driver exceptions. The tool response should be sufficient for the agent to understand normal query success/failure; Events complement responses rather than replacing them.

### OpenCode integration

Configure OpenCode to connect to the local HTTP endpoint and use a dedicated SQL agent. Treat OpenCode permissions as an additional operational barrier, not a security sandbox. Prefer deny-by-default and exact tool allowlists, and verify effective global, project, agent, plugin and automation settings. Disable unrestricted shell, filesystem edits/reads, subagents, code execution, web tools, and unrelated MCP servers for the dedicated SQL agent unless there is a specific reviewed requirement. Keep the agent unable to manipulate the backend executable or secrets.

Illustrative OpenCode V2 configuration (names and authentication syntax must be verified against the installed version):

```jsonc
{
  "$schema": "https://opencode.ai/config.json",
  "mcp": {
    "servers": {
      "querygate": {
        "type": "remote",
        "url": "http://127.0.0.1:8765/mcp",
        "codemode": false
      }
    }
  },
  "permissions": [
    {"action": "*", "resource": "*", "effect": "deny"},
    {"action": "querygate_list_connections", "resource": "*", "effect": "allow"},
    {"action": "querygate_list_tables", "resource": "*", "effect": "allow"},
    {"action": "querygate_describe_table", "resource": "*", "effect": "allow"},
    {"action": "querygate_query", "resource": "*", "effect": "allow"}
  ]
}
```

This is an illustrative permission shell, not a complete secure copy-paste deployment: add the chosen scoped MCP authentication mechanism (not database credentials), validate the actual tool names, explicitly enable only necessary event/automation actions after reviewing their exact permissions, and verify the denied operations. V1 uses `permission` objects and an older `mcp` shape; use the installed version's official schema. Never store database credentials in OpenCode configuration. Implemented MCP authentication uses the persistent per-user MCP API key (Windows Credential Manager, not a database credential) with `"oauth": false` and `"headers": {"Authorization": "Bearer <key>"}`; the desktop shows this OpenCode V2 config JSON (`mcp.servers.querygate`) on Overview while MCP is running (see §8).

## 7. MCP Events (SEP-3415)

Use the extension identifier `io.modelcontextprotocol/events` and support push delivery with a compatible modern protocol version. FastMCP's Events extension has an API to register typed payload models and emit events. Implement through the SDK; don't hand-roll an alternative notifications protocol or conflate MCP Events with a legacy SSE server. Pin dependency versions and test actual OpenCode event discovery, subscription, delivery, reconnect, deduplication, and authorization.

Candidate event types:

| Name | Safe payload |
|---|---|
| `db.query.completed` | Request ID, connection ID, duration, result count and truncation status |
| `db.query.rejected` | Request ID, connection ID, sanitized reason code |
| `db.connection.changed` | Connection ID and availability state |
| `db.credentials.required` | Connection ID and state indicating operator input required (never the credential itself) |
| `db.data.changed` (future) | Explicitly configured change summary/reference from a read-only observation source |

Event schemas are proposals. Do not send query text, database rows, secrets, raw exceptions or sensitive metadata by default. Authenticate and authorize subscriptions per caller/connection. Treat event payload as untrusted data in agents. Limit event volume and implement replay/gap handling or explicitly document no replay; use stable IDs and safe deduplication. Never configure a rejection event to automatically retry a rejected query indefinitely. Events may trigger an automation only when the operator explicitly authorizes one; automated tasks receive the same SQL restrictions as interactive queries. Data-change detection must not require agent-controlled writes, triggers, or privileged changes to production.

For the operator UI, use the private IPC channel to receive status updates. Do not make the desktop app subscribe to the agent-facing MCP event endpoint merely to observe its own backend. Reuse typed internal event models and sanitize separately for each channel.

## 8. Credentials and private IPC

- Default to entering credentials interactively in the native UI on connection/unlock. Use masked inputs; do not expose stored secrets in a connection-list response. Keep credentials only in the trusted UI/backend for as short a time as practical. The backend owns the connection pool.
- Pass secrets over inherited private IPC, not command-line arguments, process-wide environment variables, MCP calls, HTTP admin endpoints, config files, standard logs, clipboard workflows, or error messages. Use a sanitized child environment and explicitly inherit only the needed handles.
- Persistent password storage (approved 2026-12-21 by the project owner): store each saved connection's password in the **Windows Credential Manager** for the current Windows user, as a generic credential with target `QueryGate/connection/<profile-id>`; non-secret connection metadata and the selected profile live in `%LOCALAPPDATA%\QueryGate\connections.json`. Only the trusted desktop process accesses the vault; the password reaches the backend solely in `connection.test` / `connection.set` params over the inherited private pipe, and is read from the vault lazily when read-only MCP starts (or when an edit tests a blank password). Never write the password to the JSON, logs, argv, env, or diagnostics. Threat model: per-user Credential Manager/DPAPI protects the secret at rest across Windows users and offline disk access, but **not** against same-user processes (same-user code can call `CredRead` or read the DPAPI scope); record this residual risk rather than claiming isolation. `Test connection` remains optional before saving; deleting a profile deletes both its JSON entry and its vault entry.
- Persistent MCP API key and port (approved 2026-12-21 by the project owner): keep one persistent 43-character URL-safe random MCP API key in Windows Credential Manager as generic credential `QueryGate/mcp/api-key` (current user; same per-user residual same-user-process risk as above), and the non-secret `mcp_port` (default 8765) in `%LOCALAPPDATA%\QueryGate\settings.json`. The key is a local MCP bearer credential, **not a database credential**; it grants no database access by itself and is never sent to SQL Server. The desktop sends `port` and `token` inside `mcp.start` params over the private pipe; the backend validates both (port `1..65535`; URL-safe key 32–128 chars), binds loopback, and rejects mismatched keys with 401. The key persists across MCP starts and launches so the operator's OpenCode config stays stable; the desktop generates it on first run and offers **Regenerate API key** in Settings with a confirmation dialog, which stops a running MCP server first and invalidates the old key. Because the key must be placed in the operator's OpenCode config, the desktop shows the full OpenCode config JSON (including `Authorization: Bearer <key>`, `oauth: false`) on Overview only while MCP is running, as a collapsible section (collapsed by default, animated open/close, reset to collapsed when MCP starts) containing an indented, wrapped multiline block (no horizontal scrollbar), selectable and syntax-highlighted with **Copy JSON** (plus **Copy key** in Settings). That clipboard/display exception applies only to the MCP API key, never to database passwords. Never write the MCP API key to `settings.json`, `connections.json`, logs, argv, or environment variables; the operator-managed OpenCode config is outside QueryGate's files.
- Best-effort clearing of temporary buffers, disable unnecessary dumps/logging, avoid secrets in diagnostics, and never promise that Python/managed memory is securely zeroized. Credential security still depends on host permissions and sandboxing.
- UI/operator-only IPC methods are never reachable via MCP or HTTP. Bound every message size and validate the sender/channel, command and schema. Use correlated message IDs, protocol versioning, typed errors and event notifications. Keep protocol stdout separate from diagnostic stderr (or use dedicated pipe handles). Do not use `eval`, shell expansion, or arbitrary method dispatch.
- Use TLS and proper certificate validation for the database connection where available; do not silently disable verification.

Example IPC messages (protocol sketches; no credentials shown):

```json
{"id":"u1","method":"connection.list","params":{}}
{"id":"u1","result":[{"id":"analytics","dialect":"clickhouse","state":"locked"}]}
{"event":"query.rejected","data":{"request_id":"q17","code":"POLICY_REJECTED"}}
```

For credentials and policy mutation, define separate trusted IPC request schemas and only accept operator-authored actions. No agent-generated text or event should be interpreted as a permission change. Never implement an unrestricted `admin.call` method.

## 9. Native desktop application and process lifecycle

### Suggested screens

- **Overview:** backend status, MCP endpoint/connection state, active connections, executed/rejected counts.
- **Connections:** create/edit connection metadata, prompt for password, test using a trusted safe operation, connect/disconnect and lock; no unmasked password display. Show engine and enforcement status, including residual risks when appropriate.
- **Activity:** real-time query history, duration, and rejection reasons. The Activity tab shows a preview of submitted SQL for completed and rejected query calls, limited to 256 UTF-8 bytes with an ellipsis when cut short. The preview may include SQL literals. It travels only over the inherited private pipe and stays in the desktop's in-memory activity history; it is excluded from Overview, persistent audit logs, diagnostics, and MCP Events.
- **Policies:** operator-only allowlists of schemas/tables/functions, timeouts, result caps and concurrency. The global no-write invariant must not be toggleable by the agent or through a generic admin RPC. If the owner changes a policy while queries are active, define atomic snapshot/version semantics.
- **Events:** subscription status and sanitized event history.
- **Settings:** MCP port (non-secret, persisted in `%LOCALAPPDATA%\QueryGate\settings.json`), persistent MCP API key (Windows Credential Manager `QueryGate/mcp/api-key`) display/copy/regenerate with confirmation, log retention, backend start/stop and optional keep-running behavior. The Overview page shows the ready-to-paste OpenCode MCP config JSON (collapsible section collapsed by default, indented, wrapped multiline block, selectable, syntax-highlighted, Copy JSON) while the MCP server is running.

### Startup and shutdown

1. Operator launches the Zig executable. No manual companion terminal or separate backend command.
2. Supervisor resolves the bundled backend using a trusted absolute path relative to the installed application, not the current directory or agent-controlled PATH. Start it with known arguments and sanitized environment. Do not execute arbitrary user-supplied programs.
3. Establish private IPC and wait for an authenticated-by-channel ready handshake with a version/capability check and startup deadline. If the configured port is occupied by a different service, report an error; do not silently reuse a foreign endpoint.
4. Show the UI and request operator credentials. Backend starts or unlocks connections and reports enforcement state. Only authorized, successfully initialized connections become queryable. Fail closed during startup, after disconnect or on missing credentials.
5. Serve MCP tools and event streams on the configured loopback address while the app runs. Keep UI responsive; perform IPC and subprocess I/O off the UI/render thread.
6. On backend failure: show the error, stop queries, and optionally restart with explicit bounded backoff. Do not silently downgrade policy or restore unsecured sessions.
7. On app exit: stop accepting requests, cancel/finish in-flight reads under a bounded deadline, disconnect database sessions, close logs and event streams, shut down the backend, and reap the child. Ensure orphan cleanup on supervisor loss using an appropriate platform-specific mechanism. Optional tray/background mode should be a conscious operator choice; verify NanoUI support on target OS before committing.

### Packaging / one-launch requirement

Prefer packaging the Python backend with PyInstaller's **one-directory** mode initially. This bundles the interpreter and dependencies without needing a Python installation on the target machine, and avoids the overhead/temporary extraction behavior of a one-file bundle. The user gets a single application launch, not necessarily a single physical executable on disk. A single installer/portable archive can contain both executables and bundled assets.

Illustrative Windows layout (actual target platform TBD):

```text
QueryGate/
  QueryGate.exe                  # Zig + NanoUI desktop executable
  backend/
    querygate-backend.exe        # bundled Python sidecar
    _internal/                   # interpreter and dependencies
  assets/
```

On macOS use conventional app-bundle packaging; on Linux use a suitable portable archive/package and verify required desktop libraries. Build the Python sidecar on each target OS/architecture (PyInstaller is not a cross-compiler). Pin and verify NanoUI/Zig toolchains, bundle only required dependencies, and test the complete installer on a clean machine. Some native/ODBC database drivers may have additional OS dependencies and licensing requirements; record them rather than assuming every driver can be bundled. Sign distribution packages where applicable; prevent untrusted code from replacing or loading modules into the backend. No desktop bundling claim until verified on target platforms.

## 10. Repository layout (proposed)

```text
querygate/
  README.md
  docs/
    design.md
    threat-model.md
    supported-databases.md
    open-code-setup.md
  backend/
    pyproject.toml
    uv.lock
    querygate/
      main.py
      config.py
      ipc/                        # private admin protocol
      mcp/                        # tools, auth, event types
      core/                       # shared query orchestrator
      security/                   # AST policy, validation, credentials
      adapters/                   # base + first engine; ClickHouse later
      storage/                    # local SQLite audit/config
    tests/
  desktop/
    build.zig
    build.zig.zon
    src/                          # NanoUI, supervisor, IPC, views
    tests/
  packaging/
    pyinstaller/
    scripts/                      # build/install per OS
```

Keep the backend independently testable with mock adapters and simulated IPC. Do not put SQL parsing, passwords, or database drivers in the OpenCode project workspace. Do not commit credentials, private database dumps, or sensitive query logs. Keep the UI decoupled so a future UI change does not change the enforcement logic.

## 11. Audit, observability and resource controls

Record request ID, timestamp, connection alias, policy version, allowed/rejected decision, rejection category, duration, result row count, truncation and safe error code. Record operator policy changes separately. Default to redacting SQL text/literals or storing a normalized fingerprint; do not store result rows, credentials, connection strings or sensitive exceptions. If full query logging is later added, make it an explicit operator choice with protection/retention. Local logs are not tamper-proof against unrestricted same-user code; don't claim otherwise.

Operator-configured limits should include query/input size, AST complexity, per-query statement/lock time, response rows and bytes, concurrent connections, requests per interval and, per engine, scanned bytes/rows and resource/memory pressure. Initial defaults should be conservative and calibrated to the real DB workload, not invented production thresholds. Use bounded streaming; a query can be expensive despite a small result count. Cancel server-side where supported and dispose of unsafe/abandoned connections. Keep event queues bounded.

## 12. Development phases and acceptance tests

### Phase 0 — Resolve decisions and compatibility spikes

- Confirm initial database engine/version, target desktop OS/architecture, OpenCode version and allowed isolation mechanisms.
- Spike: modern Streamable HTTP MCP endpoint, OpenCode tool discovery/call and genuine SEP-3415 push delivery/reconnect. Verify exact SDK versions and authentication.
- Spike: NanoUI window, spawn bundled backend, private IPC, clean shutdown on target OS. Pin dependencies once the spikes pass.
- Agree on first supported SQL subset, required table/schema visibility, result caps and residual security risks. Build no production integration until these are agreed.

### Phase 1 — Secure headless core (disposable database only)

- Define typed adapter/policy/query/result models and a fake adapter for unit tests.
- Implement a strict AST visitor and native read-only execution for **one confirmed engine**.
- Implement connection IDs, metadata filtering, resource limits, cancellation and safe errors/audit records.
- Integrate MCP authentication and the four read tools; verify server binds only to loopback.
- Build positive, negative, recursive and dialect-specific parser tests; use property-based tests and real disposable database integration tests.

### Phase 2 — Events and operator IPC

- Register typed MCP Events, publish sanitized authorized events and test subscription behavior against OpenCode.
- Implement versioned private admin IPC and supervisor lifecycle, connection state and policy reporting.
- Verify no admin methods are exposed over agent-facing HTTP/MCP.

### Phase 3 — Native UI and distribution

- Implement connection/unlock, dashboard, query history, policy/events screens and error states in NanoUI.
- Package backend and UI together, test one-launch behavior on a clean machine, and verify shutdown/restart/unlock behavior.
- Produce user documentation for OpenCode allowlist, sandboxing options, credential handling and supported limitations.

### Phase 4 — ClickHouse and additional adapters

- Implement ClickHouse dialect rules, trusted read-only settings, streaming driver and resource limits.
- Run the full shared contract suite plus ClickHouse-specific tests against disposable instances of the supported server versions. Add other engines only when needed.

### Minimum acceptance checklist (must pass before live data)

- [ ] The user launches one desktop app; the backend starts without manual commands or installed Python, shows readiness, handles occupied ports, and exits without orphaning active sessions/processes.
- [ ] OpenCode can discover and call only the intended read tools and receive a real MCP Events push event from the gateway. Confirm this against the exact installed versions, not just a mocked client.
- [ ] Direct, nested, multi-statement, wrapped, comment-obfuscated, unsafe-function, external-source, locking and session-control write/side-effect attempts are rejected before reaching the DB. Unknown/ambiguous syntax is rejected.
- [ ] Approved SELECT, joins, aggregates, nested read-only CTEs/subqueries and metadata operations work within the supported subset.
- [ ] Use a disposable database with a deliberately write-capable test account. Inspect DB state/audit evidence before and after the security test corpus; no unauthorized persistent mutations or unapproved external effects. Independently test read-only DB mode failure and failure-closed behavior.
- [ ] Parser regression, malformed input, quoting/escaping, dialect confusion, result cap, timeout, cancellation, connection reset, concurrent workload and over-limit event tests pass.
- [ ] Credentials never appear in OpenCode config/environment, command lines, MCP schemas/responses/events, application logs, history, diagnostics or build artifacts. Inspect output paths and redaction behavior using synthetic secret markers.
- [ ] MCP has no administrative endpoints, arbitrary connection targets, generic execution methods, or policy modification capability. Local authentication/Origin/Host checks behave correctly.
- [ ] Operator policy is enforced centrally for UI and MCP. UI cannot accidentally create an unrestricted query path.
- [ ] The effective OpenCode tool allowlist is verified. If sandboxing is available, demonstrate the agent cannot access backend files/process memory, the IPC channel, or connect directly to production. If it is unavailable, clearly document the residual same-user risk; do not claim isolation that wasn't tested.
- [ ] No destructive/security test has been executed against production. The supported engine, parser and driver versions, threat-model boundaries and limitations are documented before live use.

Never rely solely on test success as a proof of absolute safety. Re-run security tests on parser, driver, runtime, or database version upgrades and keep the supported grammar conservative.

## 13. Open decisions for the owner

These were not established in the design discussion; ask before making assumptions that alter the implementation or security posture:

1. What is the **initial** database engine, version and deployment type (e.g. SQL Server, PostgreSQL, MySQL, Oracle, other)? Is a genuinely read-only endpoint available despite the existing account being read/write?
2. Which desktop OS and CPU architecture must ship first: Windows, macOS or Linux? What NanoUI platform features are required (tray/background behavior, installer, dark theme)?
3. Is the agent dedicated to SQL analysis, or does it need general shell/file/code tools? Can the machine run a process sandbox or rootless container without new host user accounts? If not, accept and document the residual same-user risk.
4. ~~Do credentials need to persist across launches, or can the operator enter/unlock them at each start? Do not choose persistent storage without owner approval.~~ **Resolved (2026-12-21, owner-approved):** persist saved connection profiles and passwords across launches: non-secret metadata in `%LOCALAPPDATA%\QueryGate\connections.json`, each password in the current user's Windows Credential Manager (`QueryGate/connection/<profile-id>`); the password is fetched lazily from the vault when read-only MCP starts. See §8 for the residual same-user-process risk.
5. Must data be live, or could an independent read-only snapshot be an option for particularly sensitive databases?
6. Which tables/schemas and query features are permitted, what result limits are appropriate, and may query text be recorded locally? Who may access the audit log?
7. Which OpenCode version/deployment is installed and what event-triggered workflow should be implemented first? Should automations be opt-in only (recommended)?
8. Is the delivery requirement a single launcher/installer (recommended), or literally one executable file containing both UI and backend? The latter adds packaging complexity without an inherent security benefit.

Pending these answers, implement interface contracts and tests with mock/disposable resources; do not assume production access.

## 14. Reference docs for the development agent

Previously reviewed documentation; consult current versions again before implementation. SDK features and experimental APIs may have changed. No end-to-end implementation has been built or tested in this design phase.

- NanoUI: <https://github.com/justrach/nanoui>
- Python backend packaging: <https://pyinstaller.org/en/stable/operating-mode.html>
- FastMCP Events: <https://gofastmcp.com/docs/servers/events>
- Events package: <https://pypi.org/project/fastmcp-events/>
- MCP Events specification working group: <https://github.com/modelcontextprotocol/ext-events> (SEP-3415)
- Official TypeScript Events SDK (alternative): <https://ts.sdk.modelcontextprotocol.io/v2/servers/events.html>
- OpenCode permissions and MCP: <https://opencode.ai/docs/permissions/> and <https://opencode.ai/docs/mcp-servers/>
- OpenCode v2.4 Events/automations release: <https://opencode.ai/changelog/v2.4.0>
- SQLGlot: <https://github.com/tobymao/sqlglot>; ClickHouse dialect: <https://sqlglot.com/sqlglot/parsers/clickhouse.html>
- PostgreSQL transaction access modes: <https://www.postgresql.org/docs/current/sql-set-transaction.html>
- MySQL read-only transaction semantics: <https://dev.mysql.com/doc/refman/8.4/en/innodb-performance-ro-txn.html>
- ClickHouse Python client: <https://clickhouse.com/integrations/python>
- ClickHouse settings constraints: <https://clickhouse.com/docs/concepts/features/configuration/settings/constraints-on-settings>
- ClickHouse changelog (review read-only enforcement fixes): <https://clickhouse.com/docs/resources/changelogs/oss/2026>
- Linux sandbox options: <https://github.com/containers/bubblewrap>; rootless Docker prerequisites: <https://docs.docker.com/engine/security/rootless/>

---

**Development agent's immediate next step:** Confirm the initial engine, target OS and OpenCode version; create a minimal backend/desktop compatibility spike with a fake adapter and synthetic credentials; then build and test the central read-only enforcement engine before enabling any real database connection. Preserve every security limitation stated above and communicate unverified assumptions to the operator.
