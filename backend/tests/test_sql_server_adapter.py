"""Live SQL Server adapter and enforcement tests.

These require the disposable fixture (see the sql-server-test-fixture skill)
and its git-ignored config next to this file. They are skipped when the config
is absent or the fixture is unreachable, so the fake-adapter unit suite still
runs standalone.
"""

import json
import pathlib
import time
import unittest
from unittest.mock import patch

import pyodbc

from backend.querygate.adapters import MetadataLimit, TableInfo, UnknownObject
from backend.querygate.service import QueryFailure, QueryResult, QueryService
from backend.querygate.sqlserver import RealSqlServerAdapter, SqlServerConfig
from backend.querygate.tsql import InvalidIdentifier, validate_query

_CONFIG = pathlib.Path(__file__).with_name("fixture_config.json")


def _config() -> SqlServerConfig:
    data = json.loads(_CONFIG.read_text(encoding="utf-8"))
    return SqlServerConfig(
        host=data["host"],
        port=data["port"],
        database=data["database"],
        username=data["login"],
        password=data["password"],
    )


def _connection_string(cfg: SqlServerConfig) -> str:
    return (
        f"DRIVER={{ODBC Driver 17 for SQL Server}};SERVER={cfg.host},{cfg.port};"
        f"UID={cfg.username};PWD={{{cfg.password}}};DATABASE={cfg.database};"
        "Encrypt=yes;TrustServerCertificate=no;"
    )


class SqlServerDescriptionTests(unittest.TestCase):
    def test_description_groups_catalog_rows_and_preserves_definitions(self):
        class CatalogCursor:
            results = {
                "DB_NAME()": (("TestDb",),),
                "sys.types": (
                    (42, "Part", "decimal", 9, 12, 2, False),
                    (42, "Tenant", "nvarchar", 100, 0, 0, False),
                    (42, "Label", "nvarchar", -1, 0, 0, True),
                    (42, "Flag", "int", 4, 10, 0, False),
                ),
                "sys.foreign_keys": (
                    (9, "FK_Parent", "other", "Parent", "Tenant", "TenantId"),
                    (9, "FK_Parent", "other", "Parent", "Part", "PartId"),
                    (10, "FK_Alternate", "dbo", "Alternate", "Part", "Id"),
                ),
                "sys.indexes": (
                    (1, "PK_Item", "CLUSTERED", True, True, False, False, None, "Tenant", False),
                    (1, "PK_Item", "CLUSTERED", True, True, False, False, None, "Part", True),
                    (2, "IX_Part", "NONCLUSTERED", False, False, False, True, "([Part]>(0))", "Part", False),
                    (3, "IX_Columnstore", "NONCLUSTERED COLUMNSTORE", False, False, False, False, None, None, None),
                ),
                "sys.check_constraints": (("CK_Part", "([Part]>(0))"), ("CK_Hidden", None)),
                "sys.default_constraints": (("DF_Part", "Part", "((1))"),),
            }

            def execute(self, sql, params=()):
                if sql.startswith("SET LOCK_TIMEOUT"):
                    self.rows = iter(())
                    return
                source = next(name for name in self.results if name in sql)
                expected = {"DB_NAME()": (), "sys.types": ("dbo", "Item")}.get(source, (42,))
                if params != expected:
                    raise AssertionError(f"unexpected parameters for {source}: {params}")
                self.rows = iter(self.results[source])

            def fetchone(self):
                return next(self.rows, None)

            def __iter__(self):
                return self.rows

            def cancel(self):
                pass

            def close(self):
                pass

        class CatalogConnection:
            def cursor(self):
                return CatalogCursor()

            def close(self):
                pass

        cfg = SqlServerConfig("localhost", 1433, "TestDb", "synthetic", "synthetic")
        adapter = RealSqlServerAdapter(cfg)
        with patch.object(adapter, "_connect", return_value=CatalogConnection()):
            result = adapter.describe_table("dbo", "Item")
            with patch("backend.querygate.sqlserver._MAX_CATALOG_TEXT", 30):
                with self.assertRaises(MetadataLimit):
                    adapter.describe_table("dbo", "Item")
            wide_rows = tuple((42, f"C{index}", "int", 4, 10, 0, True) for index in range(4097))
            with patch.dict(CatalogCursor.results, {"sys.types": wide_rows}):
                wide = adapter.describe_table("dbo", "Item")
            self.assertEqual(len(wide.columns), 4097)

        self.assertEqual(result.primary_key, ("Tenant", "Part"))
        self.assertEqual(
            [(c.name, c.data_type, c.nullable) for c in result.columns],
            [
                ("Part", "decimal(12,2)", False),
                ("Tenant", "nvarchar(50)", False),
                ("Label", "nvarchar(max)", True),
                ("Flag", "int", False),
            ],
        )
        fk, alternate = result.foreign_keys
        self.assertEqual((fk.name, fk.columns), ("FK_Parent", ("Tenant", "Part")))
        self.assertEqual((fk.referenced_schema, fk.referenced_table), ("other", "Parent"))
        self.assertEqual(fk.referenced_columns, ("TenantId", "PartId"))
        self.assertEqual(alternate.columns, ("Part",))
        pk_index, filtered, columnstore = result.indexes
        self.assertEqual([(col.name, col.descending) for col in pk_index.columns],
                         [("Tenant", False), ("Part", True)])
        self.assertTrue(filtered.has_filter)
        self.assertEqual(filtered.filter, "([Part]>(0))")
        self.assertEqual(columnstore.columns, ())
        self.assertEqual([check.definition for check in result.checks], ["([Part]>(0))", None])
        self.assertEqual([(default.column, default.definition) for default in result.defaults],
                         [("Part", "((1))")])


@unittest.skipUnless(_CONFIG.exists(), "SQL Server fixture config not present")
class RealSqlServerAdapterTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.config = _config()
        cls.adapter = RealSqlServerAdapter(cls.config)
        try:
            with cls.adapter.execute_readonly(validate_query("SELECT 1")):
                pass
        except Exception:
            raise unittest.SkipTest("SQL Server fixture is not reachable")
        cls.service = QueryService(cls.adapter)

    def _direct(self) -> pyodbc.Connection:
        return pyodbc.connect(_connection_string(self.config), timeout=5)

    def test_reads_return_seeded_data(self):
        customers = self.service.query(
            "SELECT CustomerId, Name, Region, CreatedOn FROM sales.Customers ORDER BY CustomerId"
        )
        self.assertIsInstance(customers, QueryResult)
        self.assertEqual(
            customers.rows,
            (
                (1, "Acme North", "NA", "2024-01-15"),
                (2, "Beta GmbH", "EU", "2024-02-20"),
                (3, "Gamma KK", "APAC", "2024-03-05"),
                (4, "Delta Ltd", "EU", "2024-04-10"),
                (5, "Epsilon Co", "NA", "2024-05-25"),
            ),
        )

        counts = self.service.query(
            "SELECT (SELECT COUNT(*) FROM sales.Customers) AS customers,"
            " (SELECT COUNT(*) FROM sales.Orders) AS orders,"
            " (SELECT COUNT(*) FROM ops.Fulfillment) AS fulfillment"
        )
        self.assertEqual(counts.rows, ((5, 7, 4),))

    def test_values_are_coerced_to_trusted_cell_types(self):
        result = self.service.query(
            "SELECT OrderId, Amount, OrderDate, Status FROM sales.Orders WHERE OrderId = 1001"
        )
        self.assertIsInstance(result, QueryResult)
        self.assertEqual(result.rows, ((1001, 1250.0, "2024-06-01", "SHIPPED"),))
        for cell in result.rows[0]:
            self.assertIn(type(cell), (str, int, float, bool, type(None)))

    def test_join_aggregates_return_known_totals(self):
        result = self.service.query(
            "SELECT c.Name, SUM(o.Amount) AS total FROM sales.Customers c"
            " JOIN sales.Orders o ON o.CustomerId = c.CustomerId"
            " GROUP BY c.Name ORDER BY c.Name"
        )
        self.assertEqual(
            result.rows,
            (
                ("Acme North", 1340.0),
                ("Beta GmbH", 950.6),
                ("Delta Ltd", 1500.75),
                ("Epsilon Co", 4200.0),
                ("Gamma KK", 2780.25),
            ),
        )

    def test_rows_are_capped(self):
        result = self.service.query(
            "SELECT a.OrderId FROM sales.Orders a CROSS JOIN sales.Orders b"
            " CROSS JOIN sales.Orders c CROSS JOIN sales.Orders d"
        )
        self.assertIsInstance(result, QueryResult)
        self.assertTrue(result.truncated)
        self.assertEqual(len(result.rows), 1000)

    def test_rejected_statements_never_reach_server_and_db_unchanged(self):
        statements = (
            "INSERT INTO sales.Customers (Name) VALUES ('Intruder')",
            "UPDATE sales.Orders SET Status = 'X'",
            "DELETE FROM ops.Fulfillment",
            "CREATE TABLE sales.Injected (id INT)",
            "DROP TABLE sales.Customers",
            "SELECT CustomerId INTO sales.Copied FROM sales.Customers",
            "EXEC dbo.sp_who",
            "SELECT CustomerId FROM sales.Customers WITH (UPDLOCK)",
        )
        baseline = self._count("sales.Customers")
        for sql in statements:
            with self.subTest(sql=sql):
                result = self.service.query(sql)
                self.assertIsInstance(result, QueryFailure)
                self.assertIn(result.code, {"POLICY_REJECTED", "UNSUPPORTED_SYNTAX"})
        self.assertEqual(self._count("sales.Customers"), baseline)
        # The service still serves reads after rejected input.
        self.assertIsInstance(self.service.query("SELECT COUNT(*) FROM sales.Customers"), QueryResult)

    def test_lock_wait_is_enforced(self):
        blocker = self._direct()
        try:
            cursor = blocker.cursor()
            cursor.execute("BEGIN TRANSACTION")
            # A no-op assignment holds no blocking lock, so make a real change
            # and roll it back below to leave the fixture unchanged.
            cursor.execute("UPDATE sales.Customers SET Name = 'LOCKED_BY_TEST' WHERE CustomerId = 1")
            start = time.monotonic()
            result = self.service.query("SELECT Name FROM sales.Customers WHERE CustomerId = 1")
            elapsed = time.monotonic() - start
            self.assertEqual(result.code, "QUERY_FAILED")
            self.assertGreaterEqual(elapsed, 1.0)
        finally:
            blocker.rollback()
            blocker.close()

    def test_query_timeout_is_enforced(self):
        cfg = SqlServerConfig(
            host=self.config.host, port=self.config.port, database=self.config.database,
            username=self.config.username, password=self.config.password,
            query_timeout=1, lock_timeout_ms=10000,
        )
        service = QueryService(RealSqlServerAdapter(cfg))
        blocker = self._direct()
        try:
            cursor = blocker.cursor()
            cursor.execute("BEGIN TRANSACTION")
            cursor.execute("UPDATE sales.Customers SET Name = 'LOCKED_BY_TEST' WHERE CustomerId = 1")
            start = time.monotonic()
            result = service.query("SELECT Name FROM sales.Customers WHERE CustomerId = 1")
            elapsed = time.monotonic() - start
            self.assertEqual(result.code, "QUERY_FAILED")
            self.assertLess(elapsed, 8)  # query timeout (1 s) beat the 10 s lock wait
        finally:
            blocker.rollback()
            blocker.close()

    def test_list_tables_lists_seeded_tables(self):
        tables = self.adapter.list_tables()
        self.assertIn(TableInfo("sales", "Customers", "table"), tables)
        self.assertIn(TableInfo("sales", "Orders", "table"), tables)
        self.assertIn(TableInfo("ops", "Fulfillment", "table"), tables)
        sales = self.adapter.list_tables("sales")
        self.assertEqual({t.name for t in sales}, {"Customers", "Orders"})

    def test_describe_table_returns_columns(self):
        cols = self.adapter.describe_table("sales", "Customers").columns
        self.assertEqual(
            [(c.name, c.data_type, c.nullable) for c in cols],
            [
                ("CustomerId", "int", False),
                ("Name", "nvarchar(100)", False),
                ("Region", "nvarchar(50)", False),
                ("CreatedOn", "date", False),
            ],
        )
        orders = self.adapter.describe_table("sales", "Orders").columns
        self.assertEqual(
            {c.name: c.data_type for c in orders},
            {
                "OrderId": "int",
                "CustomerId": "int",
                "OrderDate": "date",
                "Amount": "decimal(12,2)",
                "Status": "nvarchar(20)",
            },
        )

    def test_describe_table_returns_primary_keys_and_indexes(self):
        customers = self.adapter.describe_table("sales", "Customers")
        orders = self.adapter.describe_table("sales", "Orders")
        fulfillment = self.adapter.describe_table("ops", "Fulfillment")
        self.assertEqual(customers.primary_key, ("CustomerId",))
        self.assertEqual(orders.primary_key, ("OrderId",))
        self.assertEqual(fulfillment.primary_key, ("FulfillmentId",))
        pk_index, = (index for index in customers.indexes if index.is_primary_key)
        self.assertTrue(pk_index.is_unique)
        self.assertEqual(tuple(column.name for column in pk_index.columns), ("CustomerId",))

    def test_describe_unknown_table_raises(self):
        with self.assertRaises(UnknownObject):
            self.adapter.describe_table("sales", "NoSuchTable")

    def test_metadata_rejects_invalid_identifier(self):
        with self.assertRaises(InvalidIdentifier):
            self.adapter.list_tables("sys; DROP TABLE x")

    def _count(self, table: str) -> int:
        result = self.service.query(f"SELECT COUNT(*) FROM {table}")
        assert isinstance(result, QueryResult)
        return result.rows[0][0]


if __name__ == "__main__":
    unittest.main()
