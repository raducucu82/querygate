"""Typed execution boundary and a synthetic SQL Server adapter."""

from collections.abc import Generator, Iterable, Iterator
from contextlib import AbstractContextManager, contextmanager
from dataclasses import dataclass
from typing import Protocol

from .tsql import ValidatedQuery, validate_identifier

type Cell = str | int | float | bool | None
type Row = tuple[Cell, ...]


@dataclass(frozen=True, slots=True)
class AdapterRows:
    columns: tuple[str, ...]
    rows: Iterable[Row]


@dataclass(frozen=True, slots=True)
class TableInfo:
    schema: str
    name: str
    kind: str  # "table"


@dataclass(frozen=True, slots=True)
class ColumnInfo:
    name: str
    data_type: str  # Resolved type, e.g. "nvarchar(50)", "decimal(12,2)", "int"
    nullable: bool


@dataclass(frozen=True, slots=True)
class ForeignKeyInfo:
    name: str
    columns: tuple[str, ...]
    referenced_schema: str
    referenced_table: str
    referenced_columns: tuple[str, ...]


@dataclass(frozen=True, slots=True)
class IndexColumn:
    name: str
    descending: bool


@dataclass(frozen=True, slots=True)
class IndexInfo:
    name: str
    kind: str
    is_unique: bool
    is_primary_key: bool
    is_unique_constraint: bool
    has_filter: bool
    filter: str | None
    columns: tuple[IndexColumn, ...]


@dataclass(frozen=True, slots=True)
class CheckConstraint:
    name: str
    definition: str | None


@dataclass(frozen=True, slots=True)
class DefaultConstraint:
    name: str
    column: str
    definition: str | None


@dataclass(frozen=True, slots=True)
class TableSchema:
    columns: tuple[ColumnInfo, ...] = ()
    primary_key: tuple[str, ...] = ()
    foreign_keys: tuple[ForeignKeyInfo, ...] = ()
    indexes: tuple[IndexInfo, ...] = ()
    checks: tuple[CheckConstraint, ...] = ()
    defaults: tuple[DefaultConstraint, ...] = ()


class MetadataLimit(Exception):
    """The description is too large to return intact."""


class UnknownObject(Exception):
    """The requested table does not exist in the configured database."""


class SqlServerAdapter(Protocol):
    def execute_readonly(self, query: ValidatedQuery) -> AbstractContextManager[AdapterRows]:
        """Yield one row stream and close it on every context exit."""
        ...

    def list_tables(
        self, schema: str | None = None, *, limit: int = 100, offset: int = 0
    ) -> tuple[TableInfo, ...]:
        """List user tables in the current database, ordered by schema and name."""
        ...

    def describe_table(self, schema: str, table: str) -> TableSchema:
        """Return metadata visible to the configured login for one table."""
        ...


class FakeSqlServerAdapter:
    """Return a synthetic fixture; record the last call for end-to-end testing."""

    def __init__(self, result: AdapterRows | None = None) -> None:
        if result is None:
            result = AdapterRows(("id", "label"), ((1, "synthetic"),))
        self._result = result
        self.calls = 0
        self.last_query: ValidatedQuery | None = None
        self.tables_result: tuple[TableInfo, ...] = ()
        self.schema_result = TableSchema()
        self.describe_unknown = False
        self.last_schema: str | None = None
        self.last_table: str | None = None
        self.last_limit = 100
        self.last_offset = 0

    def list_tables(
        self, schema: str | None = None, *, limit: int = 100, offset: int = 0
    ) -> tuple[TableInfo, ...]:
        if schema is not None:
            validate_identifier(schema)
        self.last_schema = schema
        self.last_limit = limit
        self.last_offset = offset
        return self.tables_result

    def describe_table(self, schema: str, table: str) -> TableSchema:
        validate_identifier(schema)
        validate_identifier(table)
        self.last_schema = schema
        self.last_table = table
        if self.describe_unknown:
            raise UnknownObject
        return self.schema_result

    @contextmanager
    def execute_readonly(self, query: ValidatedQuery) -> Iterator[AdapterRows]:
        if type(query) is not ValidatedQuery:
            raise TypeError("Expected a validated T-SQL query")
        self.calls += 1
        self.last_query = query
        rows = iter(self._result.rows)
        try:
            yield AdapterRows(self._result.columns, rows)
        finally:
            if isinstance(rows, Generator):
                rows.close()
