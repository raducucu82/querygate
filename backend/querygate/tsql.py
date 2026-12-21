"""Deny-by-default AST policy for the first SQL Server query subset."""

import re
from dataclasses import dataclass
from typing import Final

from sqlglot import exp
from sqlglot.dialects.tsql import TSQL
from sqlglot.errors import ErrorLevel, ParseError
from sqlglot.generators.tsql import TSQLGenerator
from sqlglot.parsers.tsql import TSQLParser
from sqlglot.tokens import Token, TokenType

MAX_SQL_BYTES: Final = 8192
MAX_TOKENS: Final = 512
MAX_PARENS: Final = 12
MAX_NODES: Final = 512
MAX_DEPTH: Final = 32


@dataclass(frozen=True, slots=True, repr=False)
class ValidatedQuery:
    """Internal execution artifact; created by validate_query after both passes."""

    sql: str


class PolicyRejected(Exception):
    """The statement is outside the reviewed policy."""


class UnsupportedSyntax(Exception):
    """The parser or generator did not produce an unambiguous supported query."""


class InvalidIdentifier(Exception):
    """An identifier is outside the regular unquoted name rule."""


class _StrictParser(TSQLParser):
    def _warn_unsupported(self) -> None:
        # The default command fallback logs an excerpt of the submitted SQL.
        raise ParseError("Unsupported SQL syntax")


class _StrictGenerator(TSQLGenerator):
    # Avoid transpiler rewrites such as synthesizing names for CTE projections.
    TRANSFORMS = {
        node: transform
        for node, transform in TSQLGenerator.TRANSFORMS.items()
        if node not in (exp.Select, exp.CTE, exp.Subquery)
    }

    def not_sql(self, expression: exp.Not) -> str:
        predicate = expression.this
        if type(predicate) is exp.Is:
            return f"{self.sql(predicate.this)} IS NOT NULL"
        return super().not_sql(expression)


_DIALECT = TSQL()


@dataclass(frozen=True)
class _Many:
    types: tuple[type[exp.Expr], ...]
    maximum: int = MAX_NODES


_IDENTIFIER = (exp.Identifier,)
_SELECT = (exp.Select,)
_RELATION = (exp.Table, exp.Subquery)
_ARITHMETIC = (exp.Add, exp.Sub, exp.Mul)
_AGGREGATE = (exp.Count, exp.Avg, exp.Sum, exp.Min, exp.Max)
_SCALAR = (
    exp.Column, exp.Literal, exp.National, exp.Null, exp.Paren, exp.Subquery,
    exp.Div, exp.Mod, exp.Neg,
) + _ARITHMETIC + _AGGREGATE
_COMPARISON = (exp.EQ, exp.NEQ, exp.GT, exp.GTE, exp.LT, exp.LTE)
_PREDICATE = _COMPARISON + (
    exp.And, exp.Or, exp.Not, exp.Between, exp.In, exp.Is, exp.Like, exp.Exists, exp.Paren,
)

# Each exact node type maps to its required and optional fields. Tuples specify
# exact child types, _Many specifies a child list, and sets specify exact values.
_RULES = {
    exp.Select: (
        {"expressions": _Many(_SCALAR + (exp.Alias, exp.Star))},
        {"distinct": (exp.Distinct,), "limit": (exp.Limit,), "from_": (exp.From,),
         "joins": _Many((exp.Join,)), "where": (exp.Where,), "group": (exp.Group,),
         "having": (exp.Having,), "order": (exp.Order,), "with_": (exp.With,)},
    ),
    exp.Alias: ({"this": _SCALAR, "alias": _IDENTIFIER}, {}),
    exp.Star: ({}, {}),
    exp.Column: ({"this": _IDENTIFIER + (exp.Star,)}, {"table": _IDENTIFIER}),
    exp.Identifier: ({"this": str, "quoted": bool}, {}),
    exp.Literal: ({"this": str, "is_string": bool}, {}),
    exp.National: ({"this": str}, {}),
    exp.Null: ({}, {}),
    exp.Distinct: ({}, {"expressions": _Many(_SCALAR, maximum=1)}),
    exp.Limit: ({"expression": (exp.Literal,)}, {}),
    exp.From: ({"this": _RELATION}, {}),
    exp.Table: ({"this": _IDENTIFIER}, {"db": _IDENTIFIER, "alias": (exp.TableAlias,)}),
    exp.TableAlias: ({"this": _IDENTIFIER}, {"columns": _Many(_IDENTIFIER)}),
    exp.Join: (
        {"this": _RELATION},
        {"on": _PREDICATE, "side": {"LEFT", "RIGHT", "FULL"}, "kind": {"INNER", "OUTER", "CROSS"}},
    ),
    exp.Where: ({"this": _PREDICATE}, {}),
    exp.Group: ({"expressions": _Many(_SCALAR)}, {}),
    exp.Having: ({"this": _PREDICATE}, {}),
    exp.Order: ({"expressions": _Many((exp.Ordered,))}, {}),
    exp.Ordered: ({"this": _SCALAR, "nulls_first": bool}, {"desc": bool}),
    exp.With: ({"expressions": _Many((exp.CTE,))}, {}),
    exp.CTE: ({"this": _SELECT, "alias": (exp.TableAlias,)}, {}),
    exp.Subquery: ({"this": _SELECT}, {"alias": (exp.TableAlias,)}),
    exp.Paren: ({"this": _SCALAR + _PREDICATE}, {}),
    exp.Neg: ({"this": _SCALAR}, {}),
    exp.Div: ({"this": _SCALAR, "expression": _SCALAR, "typed": {True}, "safe": {False}}, {}),
    exp.Mod: ({"this": _SCALAR, "expression": _SCALAR, "safe": {False}}, {}),
    exp.Not: ({"this": _PREDICATE}, {}),
    exp.Is: ({"this": _SCALAR, "expression": (exp.Null,)}, {}),
    exp.Between: ({"this": _SCALAR, "low": _SCALAR, "high": _SCALAR}, {}),
    exp.In: ({"this": _SCALAR}, {"query": (exp.Subquery,), "expressions": _Many(_SCALAR)}),
    exp.Exists: ({"this": _SELECT}, {}),
    exp.Like: ({"this": _SCALAR, "expression": _SCALAR}, {"negate": {True}}),
    exp.Count: ({"this": _SCALAR + (exp.Star, exp.Distinct)}, {"big_int": {False}}),
    **{kind: ({"this": _SCALAR}, {}) for kind in (exp.Avg, exp.Sum, exp.Min, exp.Max)},
    **{kind: ({"this": _SCALAR, "expression": _SCALAR}, {}) for kind in _COMPARISON + _ARITHMETIC},
    **{kind: ({"this": _PREDICATE, "expression": _PREDICATE}, {}) for kind in (exp.And, exp.Or)},
}

_REGULAR_NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_]{0,127}")
_QUOTED_NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_ ]{0,127}")
_NUMBER = re.compile(r"[0-9]{1,38}(\.[0-9]{1,38})?")
_TOP_COUNT = re.compile(r"[0-9]{1,10}")


def validate_identifier(name: str) -> str:
    """Return a regular unquoted identifier, or raise InvalidIdentifier."""
    if type(name) is not str or not _REGULAR_NAME.fullmatch(name):
        raise InvalidIdentifier
    return name


def _enforce_context(node: exp.Expr, parent: exp.Expr | None) -> None:
    """Check policy invariants that depend on the node's role or other fields."""
    kind = type(node)
    args = node.args

    if kind is exp.Identifier:
        name = args["this"]
        allowed = _QUOTED_NAME if args["quoted"] else _REGULAR_NAME
        if not allowed.fullmatch(name) or name.endswith(" "):
            raise PolicyRejected
    elif kind is exp.Literal:
        if not args["is_string"] and not _NUMBER.fullmatch(args["this"]):
            raise PolicyRejected
    elif kind is exp.Limit:
        count = args["expression"]
        if count.is_string or not _TOP_COUNT.fullmatch(count.this) or int(count.this) > 2**31 - 1:
            raise PolicyRejected
    elif kind is exp.Table:
        if node.db.casefold() in {"sys", "information_schema"}:
            raise PolicyRejected
    elif kind is exp.Star:
        if type(parent) is exp.Column and (
            not parent.args.get("table") or type(parent.parent) is not exp.Select
            or parent.arg_key != "expressions"
        ):
            raise PolicyRejected
    elif kind is exp.Subquery:
        if bool(args.get("alias")) != (type(parent) in (exp.From, exp.Join)):
            raise PolicyRejected
    elif kind is exp.With:
        if parent is None or parent.parent is not None:
            raise PolicyRejected
    elif kind is exp.Distinct:
        if bool(args.get("expressions")) != (type(parent) is exp.Count):
            raise PolicyRejected
    elif kind is exp.Ordered:
        if args["nulls_first"] != (args.get("desc") is not True):
            raise PolicyRejected
    elif kind is exp.Join:
        side, join_kind, on = args.get("side"), args.get("kind"), args.get("on")
        if (side and join_kind not in (None, "OUTER")) or (not side and join_kind == "OUTER"):
            raise PolicyRejected
        if bool(on) == (join_kind == "CROSS"):
            raise PolicyRejected
    elif kind is exp.In:
        if bool(args.get("query")) == bool(args.get("expressions")):
            raise PolicyRejected
    elif kind is exp.TableAlias:
        if args.get("columns") and type(parent) not in (exp.CTE, exp.Subquery):
            raise PolicyRejected


def _check_ctes(query: exp.Expr) -> None:
    ctes = query.ctes
    names = {cte.alias.casefold() for cte in ctes}
    if len(names) != len(ctes):
        raise PolicyRejected
    for cte in ctes:
        # Only earlier CTEs are in scope. Qualified names remain table
        # references; actual database object resolution belongs to the adapter.
        if any(not table.db and table.name.casefold() in names for table in cte.find_all(exp.Table)):
            raise PolicyRejected
        names.remove(cte.alias.casefold())


def _shape(node: exp.Expr) -> tuple:
    """Validate all populated AST fields in context and return an exact structural key."""
    stack = [(node, _SELECT, None, 1)]
    shape = []
    while stack:
        current, expected, parent, depth = stack.pop()
        kind = type(current)
        if depth > MAX_DEPTH or kind not in expected or current.comments:
            raise PolicyRejected
        required, optional = _RULES[kind]
        fields = {
            key: value for key, value in current.args.items()
            if value is not None and not (type(value) is list and not value)
        }
        if not required.keys() <= fields.keys() or fields.keys() - required.keys() - optional.keys():
            raise PolicyRejected

        shape.append(kind)
        for key, value in sorted(fields.items()):
            rule = required.get(key, optional.get(key))
            if kind is exp.Paren:
                rule = expected

            if isinstance(rule, _Many):
                if type(value) is not list or not 1 <= len(value) <= rule.maximum:
                    raise PolicyRejected
                shape.append((key, len(value)))
                stack.extend((child, rule.types, current, depth + 1) for child in reversed(value))
            elif type(rule) is tuple:
                if type(value) not in rule:
                    raise PolicyRejected
                shape.append((key, 1))
                stack.append((value, rule, current, depth + 1))
            else:
                if type(rule) is set:
                    if not any(type(value) is type(option) and value == option for option in rule):
                        raise PolicyRejected
                elif type(value) is not rule:
                    raise PolicyRejected
                shape.append((key, value))
        _enforce_context(current, parent)
    _check_ctes(node)
    return tuple(shape)


def _tokens(sql: str) -> list[Token]:
    if len(sql) > MAX_SQL_BYTES or len(sql.encode("utf-8")) > MAX_SQL_BYTES or "\x00" in sql:
        raise PolicyRejected
    tokens = _DIALECT.tokenize(sql)
    if len(tokens) > MAX_TOKENS:
        raise PolicyRejected
    if not tokens:
        raise UnsupportedSyntax

    depth = 0
    end = 0
    for index, token in enumerate(tokens):
        if token.comments or sql[end:token.start].strip(" \r\n\t"):
            raise PolicyRejected
        end = token.end + 1
        kind = token.token_type
        if kind is TokenType.IDENTIFIER and sql[token.start] != "[":
            # Avoid relying on the session's QUOTED_IDENTIFIER setting.
            raise PolicyRejected
        if kind is TokenType.SEMICOLON and index != len(tokens) - 1:
            raise PolicyRejected
        if kind is TokenType.L_PAREN:
            depth += 1
            if depth > MAX_PARENS:
                raise PolicyRejected
        elif kind is TokenType.R_PAREN:
            depth -= 1
            if depth < 0:
                raise UnsupportedSyntax

    if depth or sql[end:].strip(" \r\n\t"):
        raise UnsupportedSyntax
    return tokens


def _token_signature(sql: str, tokens: list[Token]) -> list[tuple[TokenType, str]]:
    """Ignore formatting and the two literal TOP spellings, keeping literal text exact."""
    signature = []
    index = 0
    while index < len(tokens):
        token = tokens[index]
        kind = token.token_type
        raw = sql[token.start:token.end + 1]
        if kind is TokenType.SEMICOLON:
            break
        if kind is TokenType.NATIONAL_STRING:
            raw = raw[0].upper() + raw[1:]
        elif kind is TokenType.NEQ and raw == "!=":
            raw = "<>"
        elif kind not in (TokenType.STRING, TokenType.IDENTIFIER):
            raw = " ".join(raw.upper().split())
        signature.append((kind, raw))

        if kind is TokenType.TOP and index + 3 < len(tokens):
            opening, count, closing = tokens[index + 1:index + 4]
            if (opening.token_type, count.token_type, closing.token_type) == (
                TokenType.L_PAREN, TokenType.NUMBER, TokenType.R_PAREN
            ):
                signature.append((TokenType.NUMBER, count.text))
                index += 3
        index += 1
    return signature


def _check_spelling(sql: str, tokens: list[Token], normalized: str, final_tokens: list[Token]) -> None:
    # Detect consumed or rewritten syntax the generic parser could otherwise
    # normalize away (for example, LIMIT -> TOP). The generator may insert AS.
    submitted = iter(_token_signature(sql, tokens))
    current = next(submitted, None)
    for token in _token_signature(normalized, final_tokens):
        if token == current:
            current = next(submitted, None)
        elif token != (TokenType.ALIAS, "AS"):
            raise PolicyRejected
    if current is not None:
        raise PolicyRejected


def _parse(sql: str, tokens: list[Token]) -> exp.Select:
    parser = _StrictParser(dialect=_DIALECT, error_level=ErrorLevel.IMMEDIATE, max_nodes=MAX_NODES)
    statements = parser.parse(tokens, sql)
    if len(statements) != 1 or type(statements[0]) is not exp.Select:
        raise PolicyRejected
    return statements[0]


def validate_query(sql: str) -> ValidatedQuery:
    """Validate submitted and generated SQL, returning only the checked text."""
    if type(sql) is not str:
        raise UnsupportedSyntax
    try:
        tokens = _tokens(sql)
        tree = _parse(sql, tokens)
        original_shape = _shape(tree)
        normalized = _StrictGenerator(
            dialect=_DIALECT, unsupported_level=ErrorLevel.IMMEDIATE, comments=False
        ).generate(tree)
        final_tokens = _tokens(normalized)
        if _shape(_parse(normalized, final_tokens)) != original_shape:
            raise PolicyRejected
        _check_spelling(sql, tokens, normalized, final_tokens)
    except PolicyRejected:
        raise
    except Exception:
        # Exceptions can include the SQL or internal state. Discard the
        # original exception rather than chaining it to the policy error.
        pass
    else:
        return ValidatedQuery(normalized)
    raise UnsupportedSyntax
