"""Real SQL Server adapter over pyodbc with the Microsoft ODBC Driver.

The adapter opens one short-lived connection per query, executes only the
validated normalized statement, streams rows onto the single trusted cell
set, and cancels and closes everything on exit. Native limits (connect
timeout, query timeout, lock wait) are enforced in the driver/session layer.
"""

import datetime
import decimal
import uuid
from contextlib import contextmanager
from dataclasses import dataclass
from itertools import groupby
from typing import Iterable, Iterator

import pyodbc

from .adapters import (
    AdapterRows, Cell, CheckConstraint, ColumnInfo, DefaultConstraint, ForeignKeyInfo,
    IndexColumn, IndexInfo, MetadataLimit, Row, TableInfo, TableSchema, UnknownObject,
)
from .tsql import ValidatedQuery, validate_identifier

_DRIVER = "ODBC Driver 17 for SQL Server"
_MAX_CATALOG_ROWS = 4096
_MAX_TABLE_COLUMNS = 30_000  # SQL Server wide tables can use sparse column sets.
_MAX_CATALOG_TEXT = 2 * 1024 * 1024


@dataclass(frozen=True, slots=True)
class SqlServerConfig:
    host: str
    port: int
    database: str
    username: str
    password: str
    connect_timeout: int = 5
    query_timeout: int = 15
    lock_timeout_ms: int = 2000


def _coerce_cell(value: object) -> Cell:
    """Map an ODBC return value onto the single trusted cell set, or fail."""
    if value is None:
        return None
    if type(value) is bool:  # before int: bool subclasses int
        return value
    if type(value) is int:
        return value
    if type(value) is float:
        return value
    if type(value) is str:
        return value
    if type(value) is decimal.Decimal:
        return float(value)
    if type(value) in (datetime.datetime, datetime.date, datetime.time):
        return value.isoformat()
    if type(value) is uuid.UUID:
        return str(value)
    if type(value) in (bytes, bytearray):
        return value.hex()
    raise TypeError(f"Unsupported SQL value type: {type(value).__name__}")


def _catalog_text(value: object) -> str:
    cell = _coerce_cell(value)
    if type(cell) is not str:
        raise TypeError("Expected text in SQL Server catalog metadata")
    return cell


def _catalog_bool(value: object) -> bool:
    cell = _coerce_cell(value)
    if type(cell) is bool:
        return cell
    if type(cell) is int and cell in (0, 1):
        return bool(cell)
    raise TypeError("Expected a boolean in SQL Server catalog metadata")


def _column_type(name: str, max_length: object, precision: object, scale: object) -> str:
    """Resolve a SQL Server type name with its display length or precision."""
    length = _coerce_cell(max_length)
    digits = _coerce_cell(precision)
    decimals = _coerce_cell(scale)
    if type(length) is not int or type(digits) is not int or type(decimals) is not int:
        raise TypeError("Expected numeric type attributes in SQL Server catalog metadata")
    kind = name.lower()
    if kind in ("char", "varchar", "binary", "varbinary"):
        return f"{name}(max)" if length == -1 else f"{name}({length})"
    if kind in ("nchar", "nvarchar"):
        return f"{name}(max)" if length == -1 else f"{name}({length // 2})"
    if kind in ("decimal", "numeric"):
        return f"{name}({digits},{decimals})"
    return name


def _optional_catalog_text(value: object) -> str | None:
    return None if value is None else _catalog_text(value)


def _metadata_rows(
    cursor: pyodbc.Cursor, sql: str, *params: object, max_rows: int = _MAX_CATALOG_ROWS
) -> Iterator[pyodbc.Row]:
    """Bound each catalog result before grouping; never return partial metadata."""
    cursor.execute(sql, params)
    remaining = _MAX_CATALOG_TEXT
    for count, row in enumerate(cursor, start=1):
        remaining -= sum(len(value) for value in row if isinstance(value, str))
        if count > max_rows or remaining < 0:
            raise MetadataLimit
        yield row


def _group_foreign_keys(rows: Iterable[pyodbc.Row]) -> Iterator[ForeignKeyInfo]:
    for _, group in groupby(rows, key=lambda row: row[0]):
        parts = tuple(group)
        _, name, schema, table, _, _ = parts[0]
        yield ForeignKeyInfo(
            _catalog_text(name),
            tuple(_catalog_text(row[4]) for row in parts),
            _catalog_text(schema),
            _catalog_text(table),
            tuple(_catalog_text(row[5]) for row in parts),
        )


def _group_indexes(rows: Iterable[pyodbc.Row]) -> Iterator[IndexInfo]:
    for _, group in groupby(rows, key=lambda row: row[0]):
        parts = tuple(group)
        _, name, kind, unique, primary, unique_constraint, filtered, predicate, _, _ = parts[0]
        yield IndexInfo(
            _catalog_text(name), _catalog_text(kind), _catalog_bool(unique),
            _catalog_bool(primary), _catalog_bool(unique_constraint), _catalog_bool(filtered),
            _optional_catalog_text(predicate),
            tuple(IndexColumn(_catalog_text(row[8]), _catalog_bool(row[9]))
                  for row in parts if row[8] is not None),
        )


class RealSqlServerAdapter:
    """Execute validated read-only queries against one SQL Server instance."""

    def __init__(self, config: SqlServerConfig) -> None:
        self._config = config

    def _connect(self) -> pyodbc.Connection:
        cfg = self._config
        if any(ch in cfg.password for ch in ";{}"):
            raise ValueError(
                "The password contains characters unsupported by the connection string."
            )
        connection_string = (
            f"DRIVER={{{_DRIVER}}};"
            f"SERVER={cfg.host},{cfg.port};"
            f"UID={cfg.username};"
            f"PWD={{{cfg.password}}};"
            f"DATABASE={cfg.database};"
            "Encrypt=yes;TrustServerCertificate=no;"
            "ApplicationIntent=ReadOnly;"
        )
        return pyodbc.connect(connection_string, timeout=cfg.connect_timeout)

    @contextmanager
    def execute_readonly(self, query: ValidatedQuery) -> Iterator[AdapterRows]:
        if type(query) is not ValidatedQuery:
            raise TypeError("Expected a validated T-SQL query")
        cfg = self._config
        connection = self._connect()
        connection.timeout = cfg.query_timeout
        cursor = connection.cursor()
        try:
            cursor.execute(f"SET LOCK_TIMEOUT {cfg.lock_timeout_ms}")
            self._verify_session(cursor, cfg.database)
            cursor.execute(query.sql)
            columns = tuple(column[0] for column in (cursor.description or ()))
            yield AdapterRows(columns, self._stream(cursor))
        finally:
            self._close(cursor, connection)

    def list_tables(
        self, schema: str | None = None, *, limit: int = 100, offset: int = 0
    ) -> tuple[TableInfo, ...]:
        if schema is not None:
            validate_identifier(schema)
        sql = (
            "SELECT s.name, t.name FROM sys.tables AS t "
            "JOIN sys.schemas AS s ON s.schema_id = t.schema_id "
            "WHERE s.name NOT IN ('sys', 'information_schema')"
        )
        params: list[object] = []
        if schema is not None:
            sql += " AND s.name = ?"
            params.append(schema)
        sql += " ORDER BY s.name, t.name OFFSET ? ROWS FETCH NEXT ? ROWS ONLY"
        params.extend((offset, limit))

        cfg = self._config
        connection = self._connect()
        connection.timeout = cfg.query_timeout
        cursor = connection.cursor()
        try:
            cursor.execute(f"SET LOCK_TIMEOUT {cfg.lock_timeout_ms}")
            self._verify_session(cursor, cfg.database)
            cursor.execute(sql, params)
            return tuple(
                TableInfo(_catalog_text(row[0]), _catalog_text(row[1]), "table")
                for row in cursor.fetchall()
            )
        finally:
            self._close(cursor, connection)

    def describe_table(self, schema: str, table: str) -> TableSchema:
        validate_identifier(schema)
        validate_identifier(table)
        sql = (
            "SELECT t.object_id, c.name, ty.name, c.max_length, c.precision, c.scale, c.is_nullable "
            "FROM sys.columns AS c "
            "JOIN sys.tables AS t ON t.object_id = c.object_id "
            "JOIN sys.schemas AS s ON s.schema_id = t.schema_id "
            "JOIN sys.types AS ty ON ty.user_type_id = c.system_type_id "
            "WHERE s.name = ? AND t.name = ? "
            "AND s.name NOT IN ('sys', 'information_schema') "
            "ORDER BY c.column_id"
        )
        cfg = self._config
        connection = self._connect()
        connection.timeout = cfg.query_timeout
        cursor = connection.cursor()
        try:
            cursor.execute(f"SET LOCK_TIMEOUT {cfg.lock_timeout_ms}")
            self._verify_session(cursor, cfg.database)
            rows = tuple(_metadata_rows(cursor, sql, schema, table, max_rows=_MAX_TABLE_COLUMNS))
            if not rows:
                raise UnknownObject
            object_id = rows[0][0]
            columns = tuple(
                ColumnInfo(
                    _catalog_text(name),
                    _column_type(_catalog_text(kind), length, digits, decimals),
                    _catalog_bool(nullable),
                )
                for _, name, kind, length, digits, decimals, nullable in rows
            )
            indexes = self._describe_indexes(cursor, object_id)
            primary_key = next(
                (tuple(col.name for col in index.columns) for index in indexes if index.is_primary_key),
                (),
            )
            return TableSchema(
                columns=columns,
                primary_key=primary_key,
                foreign_keys=self._describe_foreign_keys(cursor, object_id),
                indexes=indexes,
                checks=self._describe_checks(cursor, object_id),
                defaults=self._describe_defaults(cursor, object_id),
            )
        finally:
            self._close(cursor, connection)

    @staticmethod
    def _describe_foreign_keys(cursor: pyodbc.Cursor, object_id: int) -> tuple[ForeignKeyInfo, ...]:
        sql = """
            SELECT fk.object_id, fk.name, rs.name, rt.name, pc.name, rc.name
            FROM sys.foreign_keys AS fk
            JOIN sys.foreign_key_columns AS fkc ON fkc.constraint_object_id = fk.object_id
            JOIN sys.tables AS rt ON rt.object_id = fkc.referenced_object_id
            JOIN sys.schemas AS rs ON rs.schema_id = rt.schema_id
            JOIN sys.columns AS pc ON pc.object_id = fkc.parent_object_id
                AND pc.column_id = fkc.parent_column_id
            JOIN sys.columns AS rc ON rc.object_id = fkc.referenced_object_id
                AND rc.column_id = fkc.referenced_column_id
            WHERE fk.parent_object_id = ? AND rs.name NOT IN ('sys', 'information_schema')
            ORDER BY fk.object_id, fkc.constraint_column_id
        """
        return tuple(_group_foreign_keys(_metadata_rows(cursor, sql, object_id)))

    @staticmethod
    def _describe_indexes(cursor: pyodbc.Cursor, object_id: int) -> tuple[IndexInfo, ...]:
        # A left join keeps named indexes that have no ordered key columns.
        sql = f"""
            SELECT i.index_id, i.name, i.type_desc, i.is_unique, i.is_primary_key,
                i.is_unique_constraint, i.has_filter,
                CASE WHEN ic.key_ordinal = 1 OR ic.key_ordinal IS NULL
                    THEN LEFT(i.filter_definition, {_MAX_CATALOG_TEXT + 1}) END,
                c.name, ic.is_descending_key
            FROM sys.indexes AS i
            LEFT JOIN sys.index_columns AS ic ON ic.object_id = i.object_id
                AND ic.index_id = i.index_id AND ic.key_ordinal > 0
            LEFT JOIN sys.columns AS c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
            WHERE i.object_id = ? AND i.index_id > 0 AND i.is_hypothetical = 0
            ORDER BY i.index_id, ic.key_ordinal
        """
        return tuple(_group_indexes(_metadata_rows(cursor, sql, object_id)))

    @staticmethod
    def _describe_checks(cursor: pyodbc.Cursor, object_id: int) -> tuple[CheckConstraint, ...]:
        sql = f"""
            SELECT name, LEFT(definition, {_MAX_CATALOG_TEXT + 1})
            FROM sys.check_constraints WHERE parent_object_id = ?
            ORDER BY object_id
        """
        return tuple(
            CheckConstraint(_catalog_text(name), _optional_catalog_text(definition))
            for name, definition in _metadata_rows(cursor, sql, object_id)
        )

    @staticmethod
    def _describe_defaults(cursor: pyodbc.Cursor, object_id: int) -> tuple[DefaultConstraint, ...]:
        sql = f"""
            SELECT d.name, c.name, LEFT(d.definition, {_MAX_CATALOG_TEXT + 1})
            FROM sys.default_constraints AS d
            JOIN sys.columns AS c ON c.object_id = d.parent_object_id
                AND c.column_id = d.parent_column_id
            WHERE d.parent_object_id = ?
            ORDER BY c.column_id
        """
        return tuple(
            DefaultConstraint(_catalog_text(name), _catalog_text(column), _optional_catalog_text(definition))
            for name, column, definition in _metadata_rows(cursor, sql, object_id)
        )

    @staticmethod
    def _verify_session(cursor: pyodbc.Cursor, database: str) -> None:
        cursor.execute("SELECT DB_NAME()")
        row = cursor.fetchone()
        if row is None or row[0] is None or str(row[0]).casefold() != database.casefold():
            raise RuntimeError("The session did not resolve to the configured database.")

    @staticmethod
    def _stream(cursor: pyodbc.Cursor) -> Iterator[Row]:
        for row in cursor:
            yield tuple(_coerce_cell(value) for value in row)

    @staticmethod
    def _close(cursor: pyodbc.Cursor, connection: pyodbc.Connection) -> None:
        for close in (cursor.cancel, cursor.close, connection.close):
            try:
                close()
            except Exception:
                pass
