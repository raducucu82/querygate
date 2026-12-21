# QueryGate headless core

From the workspace root in PowerShell:

```powershell
& .\.venv\Scripts\python.exe -m pip install -r backend/requirements.txt
& .\.venv\Scripts\python.exe -B -m unittest discover -s backend/tests -v
```

`backend.querygate.service.QueryService` accepts SQL and an optional row limit for one trusted, configured `SqlServerAdapter` instance. `FakeSqlServerAdapter` returns a synthetic fixture independently of the SQL; service tests use it to inspect the exact validated T-SQL passed to the adapter. `RealSqlServerAdapter` (in `sqlserver.py`) executes validated queries against one SQL Server over pyodbc / Microsoft ODBC Driver 17 with strict TLS, native timeouts, and cancellation; its live tests run only against the disposable fixture (see the `sql-server-test-fixture` skill).

## Supported reads

- One `SELECT`, optionally with one trailing semicolon. Projections may include column references, stars, aliases, string and ordinary decimal literals, `NULL`, basic arithmetic, `DISTINCT`, and `COUNT`, `SUM`, `AVG`, `MIN`, or `MAX`.
- `FROM` and ordinary explicit joins, filtered reads, `GROUP BY`, `HAVING`, `ORDER BY`, and literal `TOP`. Derived tables require an alias. Nonrecursive CTEs can refer to earlier CTEs; scalar, `IN`, and `EXISTS` subqueries are supported.
- Sources use one-part or `schema.object` names. There is no operator schema/table allowlist. Identifiers are intentionally restricted to ASCII letters, digits and underscores, beginning with a letter or underscore; bracketed names can additionally contain internal spaces. The policy rejects explicit system schemas and leaves actual object binding to a future live adapter.

SQLGlot tokenizes and parses the whole input with the T-SQL dialect. The policy checks populated AST fields in context, generates canonical T-SQL, then validates and compares both representations before dispatch. Unsupported or lossy rewrites are rejected. Comments, unreviewed options and functions, DML/DDL, `SELECT INTO`, locking hints, external and cross-database references, and session or transaction commands are outside the subset. Set operations, window functions, casts and more complex identifier spellings can be reviewed separately.

The core bounds SQL to 8 KiB UTF-8, 512 tokens, 12 parenthesis levels, 512 parser-created nodes and 32 AST levels. These are input and work limits; parsing currently has no independently enforced wall-clock deadline. Each query service allows one active request, including validation and adapter cleanup. It returns at most 1,000 rows and 2 MiB of compact UTF-8 JSON for the core data envelope. A row is never partially returned; the response indicates truncation.

## Live adapter: established and remaining

The real adapter (`backend/querygate/sqlserver.py`) establishes, on the disposable fixture with a deliberately write-capable login:

- **Strict TLS:** `Encrypt=yes;TrustServerCertificate=no` with full chain and hostname verification. On Windows the synthetic "QueryGate Test CA" is trusted in the current-user certificate store only, never the machine store. pymssql encrypts without verifying the chain and is not used.
- **Native limits:** 5 s connect timeout, 15 s query timeout (driver cancels the statement), and 2 s lock wait (`SET LOCK_TIMEOUT 2000`). Cancellation, stream, and connection cleanup run on every context exit. The result cap still does not bound server work, but the driver cancellation does stop the running statement.
- **Session scope fail-closed:** the adapter verifies the session resolved to the configured database (`DB_NAME()`) and refuses otherwise. `ApplicationIntent=ReadOnly` is set only as a routing hint — it is not write prevention; the deny-by-default policy is the write blocker, which the write-capable test login proves.
- **Cell coercion:** ODBC values are mapped onto the single trusted cell set (`str`/`int`/`float`/`bool`/`None`); `decimal` becomes `float`, dates/times become ISO strings, and anything unsupported fails the query.

Remaining before proposing live use: resolve one- and two-part sources against verified ordinary base tables (reject views, synonyms, external tables, computed columns, UDF-backed behavior, and any definition that could change between verification and execution); confirm the exact engine version, deployment, and native controls on a real, isolated SQL Server deployment; and audit server-side resource controls. The fake does not simulate SQL Server timeouts or cancellation; a result cap does not limit server work.
