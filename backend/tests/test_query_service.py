import json
import logging
import unittest
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from threading import Event

from backend.querygate.adapters import AdapterRows, FakeSqlServerAdapter, TableInfo
from backend.querygate.service import QueryFailure, QueryResult, QueryService


class QueryServiceTests(unittest.TestCase):
    def setUp(self):
        self.adapter = FakeSqlServerAdapter()
        self.service = QueryService(self.adapter)

    def test_sends_only_the_normalized_query(self):
        result = self.service.query("  select top (3) i.[ItemID] from sales.[Items] i; ")

        self.assertEqual(self.adapter.calls, 1)
        self.assertEqual(
            self.adapter.last_query.sql,
            "SELECT TOP 3 i.[ItemID] FROM sales.[Items] AS i",
        )
        self.assertEqual(result.columns, ("id", "label"))
        self.assertEqual(result.rows, ((1, "synthetic"),))
        self.assertFalse(result.truncated)

    def test_reviewed_read_subset(self):
        queries = (
            "SELECT DISTINCT l.id FROM arbitrary_schema.items l "
            "LEFT JOIN payments p ON l.id = p.item_id "
            "WHERE l.price BETWEEN 1 AND 10 AND p.id IS NULL "
            "ORDER BY l.id DESC",
            "SELECT category, COUNT(*), SUM(price), AVG(price), MIN(price), MAX(price) "
            "FROM items GROUP BY category HAVING COUNT(*) > 1 ORDER BY category",
            "WITH a AS (SELECT id FROM items), b AS (SELECT id FROM a) "
            "SELECT id FROM b WHERE id IN (SELECT item_id FROM payments)",
            "SELECT x.id FROM (SELECT id FROM items) x "
            "WHERE EXISTS (SELECT 1 FROM payments p WHERE p.item_id = x.id)",
            "SELECT COUNT(DISTINCT id), (SELECT MAX(price) FROM items) FROM items",
            "SELECT *, N'O''Neil' AS label FROM items ORDER BY id",
            "SELECT i.*, price / 2 AS half_price, id % 2 AS parity FROM items i "
            "WHERE i.id != 1 AND i.price IS NOT NULL AND i.label NOT LIKE 'n%'",
            "WITH c (id) AS (SELECT id FROM items) SELECT id FROM c",
        )
        for sql in queries:
            with self.subTest(sql=sql):
                calls_before = self.adapter.calls
                result = self.service.query(sql)
                self.assertIsInstance(result, QueryResult)
                self.assertEqual(self.adapter.calls, calls_before + 1)
                self.assertFalse(result.truncated)

    def test_rejected_statements_never_reach_adapter(self):
        queries = (
            "", "SELECT FROM", "SELECT 1; SELECT 2", "SELECT 1;;",
            "SELECT 1 -- comment", "/* comment */ SELECT 1",
            "INSERT INTO items VALUES (1)", "UPDATE items SET id = 1",
            "DELETE FROM items", "CREATE TABLE items (id INT)", "DROP TABLE items",
            "EXEC dbo.some_proc", "BEGIN TRANSACTION", "SET LOCK_TIMEOUT 0",
            "SELECT id INTO copy_of_items FROM items",
            "SELECT id FROM items WITH (UPDLOCK)",
            "SELECT id FROM items OPTION (MAXDOP 2)",
            "SELECT id FROM items FOR UPDATE", "SELECT id FROM items FOR XML AUTO",
            "SELECT TOP 5 PERCENT id FROM items", "SELECT TOP 5 WITH TIES id FROM items",
            "SELECT id FROM items LIMIT 2", "SELECT 1 +",
            "SELECT mystery_function(id) FROM items", "SELECT dbo.some_function(id) FROM items",
            "SELECT id FROM dbo.some_function()", "SELECT * FROM OPENROWSET('synthetic', 'value', 'value')",
            "SELECT id FROM some_db.dbo.items", "SELECT id FROM some_server.some_db.dbo.items",
            "SELECT id FROM sys.objects", "SELECT id FROM [#temporary_items]",
            "SELECT COUNT(*) FROM sys.indexes",
            "SELECT * FROM INFORMATION_SCHEMA.TABLE_CONSTRAINTS",
            "SELECT id FROM items WHERE id IN (SELECT id FROM otherdb.dbo.items)",
            "WITH c AS (SELECT id INTO copied FROM items) SELECT id FROM c",
            "WITH c AS (SELECT id FROM items WITH (UPDLOCK)) SELECT id FROM c",
            "WITH c AS (SELECT id FROM c) SELECT id FROM c",
            "WITH c AS (SELECT id FROM later_cte), later_cte AS (SELECT id FROM items) SELECT id FROM c",
            "WITH c AS (SELECT id FROM items), [C] AS (SELECT id FROM items) SELECT id FROM c",
            "SELECT id FROM items WHERE EXISTS (SELECT dbo.some_function())",
            "SELECT \"id\" FROM items",
        )
        for sql in queries:
            with self.subTest(sql=sql):
                calls_before = self.adapter.calls
                result = self.service.query(sql)
                self.assertEqual(self.adapter.calls, calls_before, "Rejected SQL invoked the adapter")
                self.assertIsInstance(result, QueryFailure)
                self.assertIn(result.code, {"POLICY_REJECTED", "UNSUPPORTED_SYNTAX"})

    def test_parser_logs_and_errors_do_not_include_input(self):
        marker = "SYNTHETIC_SQL_MARKER"
        with self.assertNoLogs("sqlglot", logging.DEBUG):
            for sql in (f"DECLARE @{marker} CURSOR FOR SELECT 1", f"SELECT '{marker}"):
                failure = self.service.query(sql)
                self.assertNotIn(marker, repr(failure))
                self.assertEqual(self.adapter.calls, 0)

    def test_bounded_input(self):
        for sql in (
            "SELECT '" + "é" * 4096 + "'",
            "SELECT " + ", ".join(["1"] * 300),
            "SELECT " + "(" * 40 + "1" + ")" * 40,
            "SELECT " + "1 + " * 80 + "1",
        ):
            with self.subTest(length=len(sql)):
                self.assertEqual(self.service.query(sql).code, "POLICY_REJECTED")
                self.assertEqual(self.adapter.calls, 0)

    def test_rows_are_capped_with_accurate_truncation(self):
        consumed = []
        closed = Event()

        def stream():
            try:
                for i in range(2000):
                    consumed.append(i)
                    yield (i,)
            finally:
                closed.set()

        adapter = FakeSqlServerAdapter(AdapterRows(("id",), stream()))
        result = QueryService(adapter).query("SELECT id FROM items", row_limit=100000)
        self.assertEqual(len(result.rows), 1000)
        self.assertTrue(result.truncated)
        self.assertEqual(len(consumed), 1001)
        self.assertTrue(closed.is_set())

        result = self.service.query("SELECT id FROM items", row_limit=1)
        self.assertFalse(result.truncated)
        failure = self.service.query("SELECT id FROM items", row_limit=True)
        self.assertEqual(failure.code, "INVALID_LIMIT")
        self.assertEqual(self.adapter.calls, 1)

    def test_encoded_response_bytes_are_capped(self):
        escaped_text = "é" * (200 * 1024)
        adapter = FakeSqlServerAdapter(AdapterRows(("label",), [(escaped_text,), (escaped_text,)]))
        result = QueryService(adapter).query("SELECT label FROM items")
        encoded = result.to_json().encode("utf-8")
        self.assertLessEqual(len(encoded), 2 * 1024 * 1024)
        self.assertEqual(json.loads(encoded)["rows"], [[escaped_text]])
        self.assertTrue(result.truncated)

    def test_column_metadata_must_fit_response_cap(self):
        adapter = FakeSqlServerAdapter(AdapterRows(("é" * (400 * 1024),), []))
        result = QueryService(adapter).query("SELECT id FROM items")
        self.assertEqual(result.code, "RESULT_LIMIT")

    def test_adapter_error_is_sanitized_and_service_can_continue(self):
        class FailOnceAdapter(FakeSqlServerAdapter):
            @contextmanager
            def execute_readonly(self, query):
                with super().execute_readonly(query) as result:
                    if self.calls == 1:
                        raise RuntimeError("SYNTHETIC_ADAPTER_SECRET")
                    yield result

        service = QueryService(FailOnceAdapter())
        failure = service.query("SELECT 1")
        self.assertEqual(failure.code, "QUERY_FAILED")
        self.assertNotIn("SYNTHETIC_ADAPTER_SECRET", repr(failure))
        self.assertFalse(service.query("SELECT 1").truncated)

    def test_adapter_cannot_suppress_result_validation_failure(self):
        class SuppressingAdapter(FakeSqlServerAdapter):
            @contextmanager
            def execute_readonly(self, query):
                with super().execute_readonly(query) as result:
                    try:
                        yield result
                    except ValueError:
                        pass

        adapter = SuppressingAdapter(AdapterRows(("id",), [()]))
        self.assertEqual(QueryService(adapter).query("SELECT 1").code, "QUERY_FAILED")

    def test_one_active_query_until_adapter_cleanup(self):
        cleaning_up = Event()
        release = Event()

        class BusyAdapter(FakeSqlServerAdapter):
            @contextmanager
            def execute_readonly(self, query):
                with super().execute_readonly(query) as result:
                    yield result
                    cleaning_up.set()
                    if not release.wait(5):
                        raise RuntimeError("test cleanup was not released")

        adapter = BusyAdapter()
        service = QueryService(adapter)
        with ThreadPoolExecutor(max_workers=1) as executor:
            active = executor.submit(service.query, "SELECT 1")
            try:
                self.assertTrue(cleaning_up.wait(5))
                self.assertEqual(service.query("SELECT 2").code, "QUERY_BUSY")
                self.assertEqual(adapter.calls, 1)
            finally:
                release.set()
            self.assertFalse(active.result(timeout=5).truncated)
        self.assertFalse(service.query("SELECT 3").truncated)

    def test_metadata_routes_to_adapter(self):
        adapter = FakeSqlServerAdapter()
        adapter.tables_result = (TableInfo("sales", "Customers", "table"),)
        service = QueryService(adapter)
        self.assertEqual(service.list_tables("sales"), adapter.tables_result)
        self.assertEqual(adapter.last_schema, "sales")

    def test_metadata_is_busy_during_an_active_query(self):
        blocked = Event()
        release = Event()

        class BlockingAdapter(FakeSqlServerAdapter):
            @contextmanager
            def execute_readonly(self, query):
                with super().execute_readonly(query) as result:
                    yield result
                    blocked.set()
                    if not release.wait(5):
                        raise RuntimeError("test cleanup was not released")

        service = QueryService(BlockingAdapter())
        with ThreadPoolExecutor(max_workers=1) as executor:
            active = executor.submit(service.query, "SELECT 1")
            try:
                self.assertTrue(blocked.wait(5))
                self.assertEqual(service.list_tables().code, "QUERY_BUSY")
                self.assertEqual(service.describe_table("s", "t").code, "QUERY_BUSY")
            finally:
                release.set()
            self.assertFalse(active.result(timeout=5).truncated)

    def test_metadata_rejects_invalid_identifiers(self):
        service = QueryService(FakeSqlServerAdapter())
        self.assertEqual(service.list_tables("a b").code, "INVALID_IDENTIFIER")
        self.assertEqual(
            service.describe_table("sales", "bad;name").code, "INVALID_IDENTIFIER"
        )

    def test_metadata_maps_unknown_object(self):
        adapter = FakeSqlServerAdapter()
        adapter.describe_unknown = True
        service = QueryService(adapter)
        self.assertEqual(service.describe_table("sales", "Nope").code, "UNKNOWN_OBJECT")

    def test_metadata_limit_is_clamped(self):
        adapter = FakeSqlServerAdapter()
        service = QueryService(adapter)
        service.list_tables(limit=999999)
        self.assertEqual(adapter.last_limit, 1000)


if __name__ == "__main__":
    unittest.main()
