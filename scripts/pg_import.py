#!/usr/bin/env python3
"""Load the integrated SQLite snapshot into a freshly built PostgreSQL schema."""

import argparse
import os
import sqlite3
import sys
from collections import defaultdict
from contextlib import closing
from dataclasses import dataclass
from graphlib import TopologicalSorter
from pathlib import Path

import psycopg
from psycopg import sql


DEFAULT_SOURCE = Path(__file__).resolve().parents[1] / 'data/final/IBA6151_Integrated.sqlite'
TABLE_COUNT = 27
# The PostgreSQL trigger fills this shared key from the release.
TARGET_MANAGED_COLUMNS = {'service_release_inspection': {'pack_id', 'composition_as_of'}}


@dataclass(frozen=True)
class SourceTable:
    name: str
    columns: tuple[str, ...]


def read_source_schema(source: sqlite3.Connection) -> dict[str, SourceTable]:
    names = source.execute(
        "SELECT lower(name), name FROM sqlite_schema "
        "WHERE type = 'table' AND name NOT GLOB 'sqlite_*' ORDER BY lower(name)"
    ).fetchall()
    if len(names) != TABLE_COUNT:
        raise ValueError(f'Expected {TABLE_COUNT} SQLite tables, found {len(names)}')

    violation = source.execute('PRAGMA foreign_key_check').fetchone()
    if violation is not None:
        child, rowid, parent, _ = violation
        raise ValueError(f'SQLite has a foreign key violation in {child} (rowid {rowid}, parent {parent})')

    tables = {}
    for name, original in names:
        columns = source.execute(
            'SELECT lower(name) FROM pragma_table_info(?) ORDER BY cid', (original,)
        )
        tables[name] = SourceTable(
            name=original,
            columns=tuple(row[0] for row in columns),
        )
    return tables


def prepare_target(target: psycopg.Connection, tables: dict[str, SourceTable]) -> list[tuple[str, str]]:
    target.execute("SET LOCAL lock_timeout = '5s'")
    # Hold the locks through the empty check, COPY and identity restarts.
    target.execute(sql.SQL('LOCK TABLE {} IN ACCESS EXCLUSIVE MODE').format(
        sql.SQL(', ').join(sql.Identifier('public', name) for name in sorted(tables))
    ))

    target_columns = defaultdict(set)
    identities = []
    for table, column, is_identity in target.execute("""
        SELECT c.table_name, c.column_name, c.is_identity = 'YES'
        FROM information_schema.columns AS c
        JOIN information_schema.tables AS t USING (table_schema, table_name)
        WHERE c.table_schema = 'public' AND t.table_type = 'BASE TABLE'
            AND c.is_generated = 'NEVER'
        ORDER BY c.table_name, c.ordinal_position
    """):
        target_columns[table].add(column)
        if is_identity:
            identities.append((table, column))

    if target_columns.keys() != tables.keys():
        missing = sorted(tables.keys() - target_columns.keys())
        extra = sorted(target_columns.keys() - tables.keys())
        raise ValueError(f'PostgreSQL table list differs from SQLite (missing={missing}, extra={extra})')
    for name, table in tables.items():
        if target_columns[name] - TARGET_MANAGED_COLUMNS.get(name, set()) != set(table.columns):
            raise ValueError(f'Column list differs for public.{name}')
        exists = target.execute(sql.SQL('SELECT EXISTS (SELECT 1 FROM {})').format(
            sql.Identifier('public', name)
        )).fetchone()[0]
        if exists:
            raise ValueError(f'public.{name} already contains data. Use a fresh target database.')
    return identities


def target_load_order(target: psycopg.Connection, tables: dict[str, SourceTable]) -> tuple[str, ...]:
    dependencies = {name: [] for name in tables}
    # Initially deferred foreign keys are checked after every table has been loaded.
    for child, parent in target.execute("""
        SELECT DISTINCT child.relname, parent.relname
        FROM pg_catalog.pg_constraint AS fk
        JOIN pg_catalog.pg_class AS child ON child.oid = fk.conrelid
        JOIN pg_catalog.pg_class AS parent ON parent.oid = fk.confrelid
        JOIN pg_catalog.pg_namespace AS child_schema ON child_schema.oid = child.relnamespace
        JOIN pg_catalog.pg_namespace AS parent_schema ON parent_schema.oid = parent.relnamespace
        WHERE fk.contype = 'f' AND NOT fk.condeferred AND child.oid <> parent.oid
            AND child_schema.nspname = 'public' AND parent_schema.nspname = 'public'
        ORDER BY 1, 2
    """):
        dependencies[child].append(parent)
    # Membership history is present before a complete lease fact can describe
    # that pack. Maintenance parents still load before the members they support.
    dependencies['lease_event_detail'].extend(('battery_pack_unit', 'lifecycle_event'))
    return tuple(TopologicalSorter(dependencies).static_order())


def replay_contract_confirmations(source, target, contracts):
    # A cancellation made in draft can predate confirmation. A later
    # cancellation of a formal line must pass the normal formal-line check.
    pending = []
    cancel = """UPDATE public.lease_contract_item SET cancelled_at = %s, cancel_reason = %s
                WHERE lease_contract_item_id = %s"""
    for when, reason, item, confirmed in source.execute("""
        SELECT i.cancelled_at, i.cancel_reason, i.lease_contract_item_id, c.confirmed_at
        FROM lease_contract_item i JOIN lease_contract c ON c.contract_id = i.contract_id
        WHERE i.cancelled_at IS NOT NULL OR i.cancel_reason IS NOT NULL
    """):
        after_confirmation, = target.execute(
            'SELECT %s::timestamptz >= %s::timestamptz', (when, confirmed)
        ).fetchone()
        if after_confirmation:
            pending.append((when, reason, item))
        else:
            target.execute(cancel, (when, reason, item))
    for contract_id, _, confirmed_at, *_ in contracts:
        if confirmed_at is not None:
            target.execute("""UPDATE public.lease_contract SET status = 'confirmed', confirmed_at = %s
                              WHERE contract_id = %s""", (confirmed_at, contract_id))
    for cancellation in pending:
        target.execute(cancel, cancellation)


def load_snapshot(source: sqlite3.Connection, target: psycopg.Connection,
                  tables: dict[str, SourceTable]) -> tuple[str, list[tuple[str, int, int]]]:
    identities = prepare_target(target, tables)
    order = target_load_order(target, tables)
    database = target.execute('SELECT current_database()').fetchone()[0]
    # The source uses Shanghai local time for timestamps without an explicit offset.
    target.execute("SET LOCAL TIME ZONE 'Asia/Shanghai'")

    source_counts = {}
    contracts = source.execute("""
        SELECT contract_id, status, confirmed_at, closed_at, cancelled_at, cancel_reason
        FROM lease_contract ORDER BY contract_id
    """).fetchall()
    for name in order:
        table = tables[name]
        # SQLite table names come from its catalog and still need identifier quoting.
        source_identifier = '"' + table.name.replace('"', '""') + '"'
        source_columns = ['"' + col.replace('"', '""') + '"' for col in table.columns]
        if name == 'lease_contract':
            # Replay the normal workflow. All original lifecycle fields are
            # restored through the same guards that apply to interactive writes.
            for column in ('status', 'confirmed_at', 'closed_at', 'cancelled_at', 'cancel_reason'):
                source_columns[table.columns.index(column)] = "'draft'" if column == 'status' else 'NULL'
        elif name == 'lease_contract_item':
            for column in ('cancelled_at', 'cancel_reason'):
                source_columns[table.columns.index(column)] = 'NULL'
        rows = source.execute(f'SELECT {", ".join(source_columns)} FROM {source_identifier}')
        statement = sql.SQL('COPY {} ({}) FROM STDIN').format(
            sql.Identifier('public', name),
            sql.SQL(', ').join(map(sql.Identifier, table.columns)),
        )
        count = 0
        with target.cursor() as cursor, cursor.copy(statement) as copy:
            for row in rows:
                copy.write_row(row)
                count += 1
        source_counts[name] = count
        if name == 'lease_contract_item':
            replay_contract_confirmations(source, target, contracts)

    for contract_id, status, confirmed_at, closed_at, cancelled_at, reason in contracts:
        target.execute("""
            UPDATE public.lease_contract
            SET status = %s, confirmed_at = %s, closed_at = %s, cancelled_at = %s, cancel_reason = %s
            WHERE contract_id = %s
            """, (status, confirmed_at, closed_at, cancelled_at, reason, contract_id))
    # The event checks now see the original closing times and the complete history.
    target.execute('SET CONSTRAINTS ALL IMMEDIATE')
    report = []
    for name, expected in sorted(source_counts.items()):
        actual = target.execute(sql.SQL('SELECT count(*) FROM {}').format(
            sql.Identifier('public', name)
        )).fetchone()[0]
        if actual != expected:
            raise ValueError(f'Row count differs for public.{name}: SQLite {expected}, PostgreSQL {actual}')
        report.append((name, expected, actual))

    for name, column in identities:
        table_id = sql.Identifier('public', name)
        column_id = sql.Identifier(column)
        maximum = target.execute(sql.SQL('SELECT max({}) FROM {}').format(column_id, table_id)).fetchone()[0]
        if maximum is not None:
            # RESTART is transactional, including in dry runs.
            target.execute(sql.SQL('ALTER TABLE {} ALTER COLUMN {} RESTART WITH {}').format(
                table_id, column_id, sql.Literal(max(1, maximum + 1))
            ))
    return database, report


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--database-url', default=os.environ.get('DATABASE_URL'),
                        help='PostgreSQL connection string (default: DATABASE_URL or libpq PG* variables)')
    parser.add_argument('--source', type=Path, default=DEFAULT_SOURCE,
                        help='SQLite snapshot (default: data/final/IBA6151_Integrated.sqlite)')
    parser.add_argument('--dry-run', action='store_true', help='Load and validate, then roll back')
    args = parser.parse_args()
    if not args.database_url and not os.environ.get('PGDATABASE'):
        parser.error('provide --database-url or set DATABASE_URL or PGDATABASE')

    try:
        with closing(sqlite3.connect(args.source.resolve().as_uri() + '?mode=ro', uri=True)) as source:
            source.execute('BEGIN')
            tables = read_source_schema(source)
            with psycopg.connect(args.database_url or '') as target:
                database, report = load_snapshot(source, target, tables)
                if args.dry_run:
                    target.rollback()
    except (sqlite3.Error, psycopg.Error, ValueError) as exc:
        print(f'Import failed: {exc}', file=sys.stderr)
        return 1

    print(f'{"Table":<30} {"SQLite":>8} {"PostgreSQL":>10}')
    for name, expected, actual in report:
        print(f'{name:<30} {expected:>8} {actual:>10}')
    mode = 'Dry run rolled back' if args.dry_run else 'Import committed'
    print(f'{mode} on {database}: {len(report)} tables, {sum(row[2] for row in report):,} rows matched.')
    return 0


if __name__ == '__main__':
    sys.exit(main())
