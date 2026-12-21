"""Single query entry point for one trusted, configured SQL Server adapter."""

import json
from dataclasses import dataclass
from threading import Lock
from typing import Final, Literal

from .adapters import (
    AdapterRows, Cell, MetadataLimit, Row, SqlServerAdapter, TableInfo, TableSchema,
    UnknownObject,
)
from .tsql import (
    InvalidIdentifier, PolicyRejected, UnsupportedSyntax, validate_identifier, validate_query,
)

MAX_ROWS: Final = 1000
MAX_RESPONSE_BYTES: Final = 2 * 1024 * 1024

type ErrorCode = Literal[
    "INVALID_LIMIT", "QUERY_BUSY", "POLICY_REJECTED", "UNSUPPORTED_SYNTAX",
    "RESULT_LIMIT", "QUERY_FAILED", "INVALID_IDENTIFIER", "UNKNOWN_OBJECT",
]


@dataclass(frozen=True, slots=True)
class QueryFailure:
    code: ErrorCode
    message: str


@dataclass(frozen=True, slots=True)
class QueryResult:
    columns: tuple[str, ...]
    rows: tuple[Row, ...]
    truncated: bool

    def to_json(self) -> str:
        return _json({"columns": self.columns, "rows": self.rows, "truncated": self.truncated})


def _json(value: object) -> str:
    # ASCII output makes character count equal to encoded UTF-8 bytes.
    return json.dumps(value, ensure_ascii=True, separators=(",", ":"), allow_nan=False)


def _text_length(values: tuple[Cell, ...]) -> int:
    return sum(len(value) for value in values if type(value) is str)


def _bounded_result(source: AdapterRows, row_limit: int) -> QueryResult | QueryFailure:
    columns = source.columns
    if type(columns) is not tuple or any(type(column) is not str for column in columns):
        raise ValueError("Adapter returned invalid columns")

    metadata_too_large = QueryFailure("RESULT_LIMIT", "Column metadata exceeds the response limit.")
    if _text_length(columns) + len(columns) > MAX_RESPONSE_BYTES:
        return metadata_too_large
    # Reserve the exact envelope with an empty rows list and the longer
    # boolean spelling (false). Each accepted row then adds only itself and
    # a comma when applicable.
    remaining = MAX_RESPONSE_BYTES - len(QueryResult(columns, (), False).to_json())
    if remaining < 0:
        return metadata_too_large

    rows: list[Row] = []
    for row in source.rows:
        if len(rows) == row_limit:
            return QueryResult(columns, tuple(rows), True)
        if type(row) is not tuple or len(row) != len(columns):
            raise ValueError("Adapter returned an invalid row")
        if any(type(cell) not in (str, int, float, bool, type(None)) for cell in row):
            raise ValueError("Adapter returned an invalid value")
        if _text_length(row) > remaining:
            return QueryResult(columns, tuple(rows), True)
        remaining -= len(_json(row)) + bool(rows)
        if remaining < 0:
            return QueryResult(columns, tuple(rows), True)
        rows.append(row)
    return QueryResult(columns, tuple(rows), False)


class QueryService:
    def __init__(self, adapter: SqlServerAdapter) -> None:
        self._adapter = adapter
        self._active = Lock()

    def query(self, sql: str, *, row_limit: int = MAX_ROWS) -> QueryResult | QueryFailure:
        if type(row_limit) is not int or row_limit < 1:
            return QueryFailure("INVALID_LIMIT", "The row limit must be a positive integer.")
        if not self._active.acquire(blocking=False):
            return QueryFailure("QUERY_BUSY", "A query is already active.")

        try:
            try:
                query = validate_query(sql)
            except PolicyRejected:
                return QueryFailure("POLICY_REJECTED", "Only the reviewed T-SQL read subset is allowed.")
            except UnsupportedSyntax:
                return QueryFailure("UNSUPPORTED_SYNTAX", "Expected one recognized T-SQL query.")

            try:
                with self._adapter.execute_readonly(query) as result:
                    return _bounded_result(result, min(row_limit, MAX_ROWS))
            except Exception:
                pass
            return QueryFailure("QUERY_FAILED", "The query could not be completed.")
        finally:
            self._active.release()

    def list_tables(
        self, schema: str | None = None, *, limit: int = 100, offset: int = 0
    ) -> tuple[TableInfo, ...] | QueryFailure:
        if not self._active.acquire(blocking=False):
            return QueryFailure("QUERY_BUSY", "A query is already active.")
        try:
            try:
                if schema is not None:
                    validate_identifier(schema)
                clamped_limit = min(max(limit, 1), MAX_ROWS)
                return self._adapter.list_tables(schema, limit=clamped_limit, offset=offset)
            except InvalidIdentifier:
                return QueryFailure("INVALID_IDENTIFIER", "The identifier is not valid.")
            except UnknownObject:
                return QueryFailure("UNKNOWN_OBJECT", "The requested table does not exist.")
            except Exception:
                return QueryFailure(
                    "QUERY_FAILED", "The metadata query could not be completed."
                )
        finally:
            self._active.release()

    def describe_table(self, schema: str, table: str) -> TableSchema | QueryFailure:
        if not self._active.acquire(blocking=False):
            return QueryFailure("QUERY_BUSY", "A query is already active.")
        try:
            try:
                validate_identifier(schema)
                validate_identifier(table)
                return self._adapter.describe_table(schema, table)
            except MetadataLimit:
                return QueryFailure("RESULT_LIMIT", "Table metadata exceeds the result limit.")
            except InvalidIdentifier:
                return QueryFailure("INVALID_IDENTIFIER", "The identifier is not valid.")
            except UnknownObject:
                return QueryFailure("UNKNOWN_OBJECT", "The requested table does not exist.")
            except Exception:
                return QueryFailure(
                    "QUERY_FAILED", "The metadata query could not be completed."
                )
        finally:
            self._active.release()
