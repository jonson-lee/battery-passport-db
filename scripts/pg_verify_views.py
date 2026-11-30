#!/usr/bin/env python3
"""Compare every PostgreSQL view with the integrated SQLite snapshot."""

from __future__ import annotations

import argparse
import sqlite3
import sys
from collections import Counter
from contextlib import closing
from datetime import date, datetime
from itertools import islice
from pathlib import Path
from zoneinfo import ZoneInfo

import psycopg
from psycopg import sql
from psycopg.conninfo import make_conninfo

from pg_import import DEFAULT_SOURCE


VIEW_COUNT = 14
SOURCE_TIME_ZONE = ZoneInfo("Asia/Shanghai")


def normalize_source_value(value: object, pg_type: str) -> object:
    if pg_type == "timestamptz" and isinstance(value, str):
        instant = datetime.fromisoformat(value)
        # Like the importer, interpret offset-free snapshot values as Shanghai time.
        return instant.replace(tzinfo=SOURCE_TIME_ZONE) if instant.tzinfo is None else instant
    if pg_type == "timestamp" and isinstance(value, str):
        return datetime.fromisoformat(value)
    if pg_type == "date" and isinstance(value, str):
        return date.fromisoformat(value)
    if pg_type == "bool" and type(value) is int and value in (0, 1):
        return bool(value)
    return value


def compare_view(
    source: sqlite3.Connection, target: psycopg.Connection, source_name: str, target_name: str,
) -> bool:
    source_identifier = '"' + source_name.replace('"', '""') + '"'
    source_cursor = source.execute(f"SELECT * FROM {source_identifier}")
    target_cursor = target.execute(
        sql.SQL("SELECT * FROM {}").format(sql.Identifier("public", target_name))
    )
    source_columns = tuple(column[0] for column in source_cursor.description)
    target_columns = tuple(column.name for column in target_cursor.description)
    if source_columns != target_columns:
        print(f"FAIL {target_name}: columns differ.", file=sys.stderr)
        print(f"  SQLite:     {source_columns}", file=sys.stderr)
        print(f"  PostgreSQL: {target_columns}", file=sys.stderr)
        return False

    target_types = tuple(target.adapters.types[column.type_code].name for column in target_cursor.description)
    expected = Counter(
        tuple(normalize_source_value(value, pg_type) for value, pg_type in zip(row, target_types))
        for row in source_cursor
    )
    actual = Counter(target_cursor)
    if expected == actual:
        print(f"PASS {target_name}: {expected.total():,} rows match")
        return True

    print(
        f"FAIL {target_name}: SQLite {expected.total():,} rows, PostgreSQL {actual.total():,} rows.",
        file=sys.stderr,
    )
    for label, delta in (("SQLite only", expected - actual), ("PostgreSQL only", actual - expected)):
        for row, count in islice(delta.items(), 2):
            print(f"  {label} ({count} occurrence(s)): {repr(row)[:300]}", file=sys.stderr)
    return False


def verify_views(source: sqlite3.Connection, target: psycopg.Connection) -> bool:
    source_views = {
        name.lower(): name for (name,) in source.execute("SELECT name FROM sqlite_schema WHERE type = 'view'")
    }
    if len(source_views) != VIEW_COUNT:
        raise ValueError(f"Expected {VIEW_COUNT} SQLite views, found {len(source_views)}")

    target_views = {name for (name,) in target.execute("""
        SELECT c.relname
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        WHERE c.relkind = 'v' AND n.nspname = 'public'
        """)}
    missing = sorted(source_views.keys() - target_views)
    extra = sorted(target_views - source_views.keys())
    if missing or extra:
        print(f"FAIL view names: missing={missing}, extra={extra}", file=sys.stderr)

    failed = bool(missing or extra)
    for name in sorted(source_views.keys() & target_views):
        if not compare_view(source, target, source_views[name], name):
            failed = True
    return not failed


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    destination = parser.add_mutually_exclusive_group(required=True)
    destination.add_argument("-d", "--database", help="PostgreSQL database name (uses libpq PG* settings)")
    destination.add_argument("--database-url", help="PostgreSQL libpq connection string")
    parser.add_argument("--source", type=Path, default=DEFAULT_SOURCE, help="Integrated SQLite snapshot")
    args = parser.parse_args()
    if not (args.database or args.database_url):
        parser.error("provide a non-empty database name or connection string")

    try:
        conninfo = args.database_url if args.database_url is not None else make_conninfo(dbname=args.database)
        source_uri = args.source.resolve().as_uri() + "?mode=ro"
        with closing(sqlite3.connect(source_uri, uri=True)) as source, psycopg.connect(
            conninfo, connect_timeout=5, application_name="iba6151_view_verification",
        ) as target:
            source.execute("BEGIN")
            target.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
            target.execute("SET LOCAL TIME ZONE 'UTC'")
            target.execute("SET LOCAL statement_timeout = '15s'")
            if not verify_views(source, target):
                return 1
    except (sqlite3.Error, psycopg.Error, ValueError) as error:
        print(f"FAIL view verification: {error}", file=sys.stderr)
        return 1
    print(f"All {VIEW_COUNT} PostgreSQL views match the SQLite snapshot.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
