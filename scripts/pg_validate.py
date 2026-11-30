#!/usr/bin/env python3
"""Run 40 read-only checks on the PostgreSQL implementation and its SQLite baseline."""

from __future__ import annotations

import argparse
import sqlite3
import sys
from collections import Counter
from collections.abc import Iterable
from contextlib import closing
from pathlib import Path

import psycopg
from psycopg import sql
from psycopg.conninfo import make_conninfo

from pg_import import DEFAULT_SOURCE, SourceTable, read_source_schema
from pg_verify_views import normalize_source_value


TABLE_GROUPS = {
    "Asset and provenance": (
        "data_source", "organization", "battery_unit", "battery_unit_source", "lifecycle_event",
    ),
    "Diagnostics": (
        "battery_unit_curve_reference", "chargereferencecurve", "dischargereferencecurve",
        "diagnostictest", "testmeasurement", "matchresult",
    ),
    "Eligibility": (
        "use_purpose", "purpose_criterion", "eligibility_assessment", "assessment_metric", "purpose_evaluation",
    ),
    "Pack assembly and release": (
        "battery_pack", "maintenance_event", "assembly_job", "battery_pack_unit",
        "pack_inspection", "service_release", "service_release_inspection",
    ),
    "Leasing": ("storage_project", "lease_contract", "lease_contract_item", "lease_event_detail"),
}

# Each query returns violations. A result row is an offending key or a schema issue.
SQL_CHECKS = (
    ("Foreign keys", (
        ("Declared foreign keys are valid, including the cross-module keys", """
            WITH required(table_name, constraint_name) AS (VALUES
                ('lifecycle_event', 'lifecycle_event_pack_fk'),
                ('lifecycle_event', 'lifecycle_event_lease_item_pack_fk'),
                ('eligibility_assessment', 'eligibility_assessment_best_match_fk'),
                ('maintenance_event', 'maintenance_event_typed_parent_fk'),
                ('battery_pack_unit', 'pack_unit_add_job_pack_fk'),
                ('battery_pack_unit', 'pack_unit_remove_job_pack_fk'),
                ('battery_pack_unit', 'battery_pack_unit_eligible_assessment_fkey'),
                ('service_release_inspection', 'service_release_inspection_release_fkey'),
                ('service_release_inspection', 'service_release_inspection_inspection_fkey')
            ), declared AS (
                SELECT table_ref.relname::text AS table_name, fk.conname::text AS constraint_name, fk.convalidated
                FROM pg_catalog.pg_constraint AS fk
                JOIN pg_catalog.pg_class AS table_ref ON table_ref.oid = fk.conrelid
                WHERE fk.contype = 'f' AND table_ref.relnamespace = 'public'::regnamespace
            )
            SELECT table_name, constraint_name FROM declared WHERE NOT convalidated
            UNION ALL
            SELECT table_name, constraint_name FROM required
            EXCEPT SELECT table_name, constraint_name FROM declared WHERE convalidated
        """),
        ("Asset provenance references existing units, sources, and organizations", """
            SELECT s.unit_source_id FROM battery_unit_source AS s
            LEFT JOIN battery_unit AS u ON u.unit_id = s.unit_id
            LEFT JOIN data_source AS d ON d.source_id = s.source_id
            WHERE u.unit_id IS NULL OR d.source_id IS NULL
            UNION ALL
            SELECT u.unit_id FROM battery_unit AS u
            LEFT JOIN organization AS origin ON origin.organization_id = u.physical_source_org_id
            LEFT JOIN organization AS owner ON owner.organization_id = u.current_owner_org_id
            WHERE (u.physical_source_org_id IS NOT NULL AND origin.organization_id IS NULL)
               OR (u.current_owner_org_id IS NOT NULL AND owner.organization_id IS NULL)
        """),
        ("Diagnostics reference existing units, tests and both curve catalogs", """
            SELECT t.test_id FROM diagnostictest AS t
            LEFT JOIN battery_unit AS u ON u.unit_id = t.unit_id
            WHERE u.unit_id IS NULL
            UNION ALL
            SELECT m.test_id FROM testmeasurement AS m
            LEFT JOIN diagnostictest AS t ON t.test_id = m.test_id
            WHERE t.test_id IS NULL
            UNION ALL
            SELECT r.test_id FROM matchresult AS r
            LEFT JOIN diagnostictest AS t ON t.test_id = r.test_id
            LEFT JOIN chargereferencecurve AS c ON c.curve_id = r.charge_curve_id
            LEFT JOIN dischargereferencecurve AS d ON d.curve_id = r.discharge_curve_id
            WHERE t.test_id IS NULL OR c.curve_id IS NULL OR d.curve_id IS NULL
        """),
        ("Assessment evidence references the assigned diagnostic unit and comparison group", """
            SELECT a.assessment_id FROM eligibility_assessment AS a
            LEFT JOIN diagnostictest AS t ON t.test_id = a.test_id AND t.unit_id = a.unit_id
            LEFT JOIN matchresult AS r ON r.test_id = a.test_id AND r.group_no = a.group_no
            WHERE t.test_id IS NULL OR r.test_id IS NULL
        """),
        ("Pack member rows reference existing packs and battery units", """
            SELECT m.pack_unit_id FROM battery_pack_unit AS m
            LEFT JOIN battery_pack AS p ON p.pack_id = m.pack_id
            LEFT JOIN battery_unit AS u ON u.unit_id = m.unit_id
            WHERE p.pack_id IS NULL OR u.unit_id IS NULL
        """),
        ("Lease project, contract, pack, and lifecycle references resolve", """
            SELECT c.contract_id FROM lease_contract AS c
            LEFT JOIN storage_project AS p ON p.project_id = c.project_id
            WHERE p.project_id IS NULL
            UNION ALL
            SELECT i.lease_contract_item_id FROM lease_contract_item AS i
            LEFT JOIN lease_contract AS c ON c.contract_id = i.contract_id
            LEFT JOIN battery_pack AS p ON p.pack_id = i.pack_id
            WHERE c.contract_id IS NULL OR p.pack_id IS NULL
            UNION ALL
            SELECT e.event_id FROM lifecycle_event AS e
            LEFT JOIN lease_contract_item AS i
                ON i.lease_contract_item_id = e.lease_contract_item_id AND i.pack_id = e.battery_pack_id
            WHERE e.lease_contract_item_id IS NOT NULL AND i.lease_contract_item_id IS NULL
        """),
    )),
    ("Uniqueness", (
        ("Reported identifiers are unique within their namespace", """
            SELECT identifier_namespace, external_identifier FROM battery_unit
            WHERE identifier_namespace IS NOT NULL AND external_identifier IS NOT NULL
            GROUP BY identifier_namespace, external_identifier HAVING count(*) > 1
        """),
        ("Each diagnostic test has exactly one best comparison", """
            SELECT t.test_id FROM diagnostictest AS t
            LEFT JOIN matchresult AS m ON m.test_id = t.test_id AND m.is_best
            GROUP BY t.test_id HAVING count(m.test_id) <> 1
        """),
        ("An assessment records at most one value per metric", """
            SELECT assessment_id, metric_name FROM assessment_metric
            GROUP BY assessment_id, metric_name HAVING count(*) > 1
        """),
        ("An assessment assigns each eligible-purpose rank only once", """
            SELECT assessment_id, rank_no FROM purpose_evaluation WHERE rank_no IS NOT NULL
            GROUP BY assessment_id, rank_no HAVING count(*) > 1
        """),
        ("Membership intervals do not overlap for a unit", """
            SELECT a.pack_unit_id, b.pack_unit_id FROM battery_pack_unit AS a
            JOIN battery_pack_unit AS b ON b.unit_id = a.unit_id AND b.pack_unit_id > a.pack_unit_id
            WHERE tstzrange(a.joined_at, a.removed_at, '[)') && tstzrange(b.joined_at, b.removed_at, '[)')
        """),
        ("Membership intervals do not overlap at a pack position", """
            SELECT a.pack_unit_id, b.pack_unit_id FROM battery_pack_unit AS a
            JOIN battery_pack_unit AS b ON b.pack_id = a.pack_id AND b.position_code = a.position_code
                AND b.pack_unit_id > a.pack_unit_id
            WHERE tstzrange(a.joined_at, a.removed_at, '[)') && tstzrange(b.joined_at, b.removed_at, '[)')
        """),
    )),
    ("Business rules", (
        ("Registered units have verified ownership and source records", """
            SELECT u.unit_id FROM battery_unit AS u
            WHERE u.registration_status = 'registered'
                AND (u.current_owner_org_id IS NULL OR u.ownership_status <> 'verified' OR NOT EXISTS (
                    SELECT 1 FROM battery_unit_source AS s
                    WHERE s.unit_id = u.unit_id AND s.source_verification_status = 'verified'
                ))
        """),
        ("Final purposes and scores correspond to assessment status", """
            SELECT assessment_id FROM eligibility_assessment
            WHERE (status = 'final' AND (
                    final_purpose_id IS NULL OR (final_purpose_id = 10) <> (final_score IS NULL)
                  ))
               OR (status <> 'final' AND (final_purpose_id IS NOT NULL OR final_score IS NOT NULL))
        """),
        ("Assessment evidence selects the best diagnostic comparison", """
            SELECT a.assessment_id FROM eligibility_assessment AS a
            JOIN matchresult AS m ON m.test_id = a.test_id AND m.group_no = a.group_no
            WHERE m.is_best IS NOT TRUE
        """),
        ("Final assessments evaluate all nine purposes and pending assessments have none", """
            SELECT a.assessment_id FROM eligibility_assessment AS a
            LEFT JOIN purpose_evaluation AS p ON p.assessment_id = a.assessment_id
            GROUP BY a.assessment_id, a.status
            HAVING count(p.purpose_id) <> CASE WHEN a.status = 'final' THEN 9 ELSE 0 END
        """),
        ("Final assessments select the top-ranked purpose or the recycling fallback", """
            SELECT a.assessment_id FROM eligibility_assessment AS a
            WHERE a.status = 'final' AND (
                (a.final_purpose_id = 10 AND EXISTS (
                    SELECT 1 FROM purpose_evaluation AS p
                    WHERE p.assessment_id = a.assessment_id AND p.is_eligible
                ))
                OR (a.final_purpose_id <> 10 AND NOT EXISTS (
                    SELECT 1 FROM purpose_evaluation AS p WHERE p.assessment_id = a.assessment_id
                        AND p.purpose_id = a.final_purpose_id AND p.is_eligible AND p.rank_no = 1
                ))
            )
        """),
        ("Installed members have a final non-fallback assessment of the same unit", """
            SELECT m.pack_unit_id FROM battery_pack_unit AS m
            LEFT JOIN eligibility_assessment AS a ON a.assessment_id = m.assessment_id
            WHERE a.unit_id IS DISTINCT FROM m.unit_id OR a.status IS DISTINCT FROM 'final'
               OR a.final_purpose_id IS NULL OR a.final_purpose_id NOT BETWEEN 1 AND 9
        """),
        ("Pack maintenance details and maintenance lifecycle events share the same key", """
            SELECT d.maintenance_id FROM maintenance_event AS d
            LEFT JOIN lifecycle_event AS e ON e.event_id = d.maintenance_id
            WHERE e.event_type IS DISTINCT FROM 'maintenance' OR e.battery_pack_id IS NULL
            UNION ALL
            SELECT e.event_id FROM lifecycle_event AS e
            LEFT JOIN maintenance_event AS d ON d.maintenance_id = e.event_id
            WHERE e.event_type = 'maintenance' AND e.battery_pack_id IS NOT NULL AND d.maintenance_id IS NULL
        """),
        ("Release evidence matches the pack and composition snapshot", """
            SELECT e.release_code, e.inspection_code FROM service_release_inspection AS e
            LEFT JOIN service_release AS r ON r.release_code = e.release_code
            LEFT JOIN pack_inspection AS i ON i.inspection_code = e.inspection_code
            WHERE (e.pack_id, e.composition_as_of) IS DISTINCT FROM (r.pack_id, r.composition_as_of)
               OR (e.pack_id, e.composition_as_of) IS DISTINCT FROM (i.pack_id, i.composition_as_of)
               OR r.composition_order IS DISTINCT FROM i.composition_order
        """),
        ("Allowed releases have passing inspection evidence", """
            SELECT r.release_code FROM service_release AS r
            WHERE r.decision_result = 'allowed' AND NOT EXISTS (
                SELECT 1 FROM service_release_inspection AS e
                JOIN pack_inspection AS i ON i.inspection_code = e.inspection_code
                WHERE e.release_code = r.release_code AND i.pack_id = r.pack_id
                    AND i.composition_as_of = r.composition_as_of
                    AND i.composition_order IS NOT DISTINCT FROM r.composition_order
                    AND i.inspected_at <= r.decided_at
                    AND i.inspection_result IN ('pass', 'pass_with_observation')
            )
        """),
        ("Confirmed contracts retain an uncancelled item", """
            SELECT c.contract_id FROM lease_contract AS c
            WHERE c.status = 'confirmed' AND NOT EXISTS (
                SELECT 1 FROM lease_contract_item AS i
                WHERE i.contract_id = c.contract_id AND i.cancelled_at IS NULL
            )
        """),
        ("Lease details attach to handover or return events and the correct pack item", """
            SELECT e.event_id FROM lifecycle_event AS e
            FULL JOIN lease_event_detail AS d ON d.event_id = e.event_id
            WHERE (d.event_id IS NOT NULL AND (
                e.event_type IS NULL OR e.event_type NOT IN ('lease_out', 'lease_return')
            )) OR (e.event_type IN ('lease_out', 'lease_return') AND (
                d.event_id IS NULL OR e.lease_contract_item_id IS NULL OR e.battery_pack_id IS NULL
            ))
        """),
        ("Lease corrections preserve the item, pack, and event type", """
            SELECT d.event_id FROM lease_event_detail AS d
            JOIN lifecycle_event AS correction ON correction.event_id = d.event_id
            LEFT JOIN lifecycle_event AS original ON original.event_id = d.supersedes_event_id
            WHERE d.supersedes_event_id IS NOT NULL AND (
                (correction.lease_contract_item_id, correction.battery_pack_id, correction.event_type)
                    IS DISTINCT FROM (original.lease_contract_item_id, original.battery_pack_id, original.event_type)
                OR correction.recorded_at <= original.recorded_at
            )
        """),
    )),
    ("Types and timestamps", (
        ("Lifecycle events are recorded at or after occurrence", """
            SELECT event_id FROM lifecycle_event WHERE recorded_at < occurred_at
        """),
        ("Membership and assembly intervals have positive durations", """
            SELECT pack_unit_id::text FROM battery_pack_unit WHERE removed_at <= joined_at
            UNION ALL
            SELECT job_code FROM assembly_job WHERE ended_at <= started_at
        """),
        ("Inspection and release dates follow their composition snapshots", """
            SELECT inspection_code FROM pack_inspection WHERE composition_as_of > inspected_at
            UNION ALL
            SELECT release_code FROM service_release WHERE composition_as_of > decided_at
        """),
    )),
    ("View consistency", (
        ("Current composition includes exactly the memberships at the demo instant", """
            WITH expected AS (
                SELECT pack_unit_id, pack_id, unit_id, position_code, joined_at
                FROM battery_pack_unit WHERE joined_at <= public.demo_snapshot_at()
                  AND (removed_at IS NULL OR removed_at > public.demo_snapshot_at())
            ), actual AS (
                SELECT pack_unit_id, pack_id, unit_id, position_code, joined_at
                FROM v_part4_pack_current_composition
            )
            (SELECT * FROM expected EXCEPT ALL SELECT * FROM actual)
            UNION ALL
            (SELECT * FROM actual EXCEPT ALL SELECT * FROM expected)
        """),
        ("Pack service-state counts agree with membership at the demo instant", """
            SELECT p.pack_id FROM battery_pack AS p
            LEFT JOIN v_part4_pack_service_state AS v ON v.pack_id = p.pack_id
            LEFT JOIN battery_pack_unit AS m ON m.pack_id = p.pack_id AND m.joined_at <= public.demo_snapshot_at()
                AND (m.removed_at IS NULL OR m.removed_at > public.demo_snapshot_at())
            WHERE p.recorded_at <= public.demo_snapshot_at() AND (p.formed_at IS NULL OR p.formed_at <= public.demo_snapshot_at())
            GROUP BY p.pack_id
            HAVING count(DISTINCT m.pack_unit_id) IS DISTINCT FROM max(v.current_member_count)
        """),
        ("Contract summaries reconcile with item rows and item-state counts", """
            WITH item_states AS (
                SELECT contract_id, count(*) AS total,
                    count(*) FILTER (WHERE item_status = 'cancelled') AS cancelled,
                    count(*) FILTER (WHERE item_status = 'returned') AS returned,
                    count(*) FILTER (WHERE item_status = 'on_lease') AS on_lease,
                    count(*) FILTER (WHERE item_status = 'reserved') AS reserved,
                    sum(overdue) AS overdue
                FROM v_part5_item_state GROUP BY contract_id
            )
            SELECT c.contract_id FROM lease_contract AS c
            LEFT JOIN v_part5_contract_summary AS v ON v.contract_id = c.contract_id
            LEFT JOIN item_states AS s ON s.contract_id = c.contract_id
            WHERE (v.item_count, v.cancelled_item_count, v.returned_item_count,
                    v.on_lease_item_count, v.reserved_item_count, v.overdue_item_count)
                IS DISTINCT FROM (
                    (SELECT count(*) FROM lease_contract_item AS i WHERE i.contract_id = c.contract_id),
                    coalesce(s.cancelled, 0), coalesce(s.returned, 0),
                    coalesce(s.on_lease, 0), coalesce(s.reserved, 0), coalesce(s.overdue, 0)
                ) OR coalesce(s.total, 0) IS DISTINCT FROM v.item_count
        """),
        ("Reservation conflict view is empty and effective handover dates are consistent", """
            SELECT item_a_id FROM v_part5_reservation_conflicts
            UNION ALL
            SELECT lease_contract_item_id FROM v_part5_item_state
            WHERE actual_handover_at < planned_start_at OR actual_handover_at >= planned_end_at
               OR (actual_return_at IS NOT NULL AND (
                    actual_handover_at IS NULL OR actual_return_at < actual_handover_at
               ))
        """),
    )),
)


class Validation:
    def __init__(self) -> None:
        self.total = 0
        self.failed = 0

    def check(self, label: str, violations: Iterable[object]) -> None:
        self.total += 1
        examples = list(violations)
        if examples:
            self.failed += 1
            print(f"FAIL {self.total:02d} {label}")
            for example in examples[:3]:
                print(f"        {example}")
        else:
            print(f"PASS {self.total:02d} {label}")


def sqlite_identifier(name: str) -> str:
    return '"' + name.replace('"', '""') + '"'


def compare_structure(
    report: Validation,
    source: sqlite3.Connection,
    target: psycopg.Connection,
    tables: dict[str, SourceTable],
) -> None:
    print("\nRows and primary keys")
    target_names = {name for (name,) in target.execute("""
        SELECT relname FROM pg_catalog.pg_class
        WHERE relkind = 'r' AND relnamespace = 'public'::regnamespace
    """)}
    report.check("Public table names match the integrated snapshot", sorted(tables.keys() ^ target_names))

    for label, names in TABLE_GROUPS.items():
        problems = []
        for name in names:
            if name not in tables or name not in target_names:
                problems.append(f"{name}: table missing from source or target")
                continue
            source_name = sqlite_identifier(tables[name].name)
            expected = source.execute(f"SELECT count(*) FROM {source_name}").fetchone()[0]
            query = sql.SQL("SELECT count(*) FROM {}").format(sql.Identifier("public", name))
            actual = target.execute(query).fetchone()[0]
            if expected != actual:
                problems.append(f"{name}: SQLite={expected:,}, PostgreSQL={actual:,}")
        report.check(f"{label} table row counts match ({len(names)} tables)", problems)

    source_keys = {
        name: tuple(column for (column,) in source.execute(
            "SELECT lower(name) FROM pragma_table_info(?) WHERE pk > 0 ORDER BY pk", (table.name,),
        ))
        for name, table in tables.items()
    }
    target_keys = {name: tuple(columns) for name, columns in target.execute("""
        SELECT table_ref.relname, array_agg(att.attname::text ORDER BY key_column.ordinality)
        FROM pg_catalog.pg_constraint AS pk
        JOIN pg_catalog.pg_class AS table_ref ON table_ref.oid = pk.conrelid
        CROSS JOIN LATERAL unnest(pk.conkey) WITH ORDINALITY AS key_column(attnum, ordinality)
        JOIN pg_catalog.pg_attribute AS att ON att.attrelid = pk.conrelid AND att.attnum = key_column.attnum
        WHERE pk.contype = 'p' AND table_ref.relnamespace = 'public'::regnamespace
        GROUP BY table_ref.relname
    """)}
    report.check("Every table has the same primary-key columns in the same order", [
        f"{table}: SQLite={source_keys.get(table)}, PostgreSQL={target_keys.get(table)}"
        for table in sorted(tables.keys() | target_names)
        if not source_keys.get(table) or source_keys.get(table) != target_keys.get(table)
    ])

    problems = []
    for name, key in source_keys.items():
        if not key or key != target_keys.get(name):
            problems.append(f"{name}: matching primary key required for row identity comparison")
            continue
        columns = ", ".join(map(sqlite_identifier, key))
        source_name = sqlite_identifier(tables[name].name)
        expected = Counter(source.execute(f"SELECT {columns} FROM {source_name}"))
        query = sql.SQL("SELECT {} FROM {}").format(
            sql.SQL(", ").join(map(sql.Identifier, key)), sql.Identifier("public", name),
        )
        actual = Counter(target.execute(query))
        if any(None in values for values in expected.keys() | actual.keys()):
            problems.append(f"{name}: null primary-key value")
        elif expected != actual:
            problems.append(f"{name}: {(expected - actual).total()} missing, {(actual - expected).total()} unexpected keys")
    report.check("Primary-key values match for all rows and contain no nulls", problems)


def compare_lifecycle_times(
    report: Validation, source: sqlite3.Connection, target: psycopg.Connection,
) -> None:
    expected = {
        event_id: tuple(normalize_source_value(value, "timestamptz") for value in (occurred_at, recorded_at))
        for event_id, occurred_at, recorded_at in source.execute(
            "SELECT event_id, occurred_at, recorded_at FROM lifecycle_event"
        )
    }
    actual = {
        event_id: (occurred_at, recorded_at)
        for event_id, occurred_at, recorded_at in target.execute(
            "SELECT event_id, occurred_at, recorded_at FROM lifecycle_event"
        )
    }
    report.check("Lifecycle timestamps represent the same instants after import", [
        f"{event_id}: SQLite={expected.get(event_id)}, PostgreSQL={actual.get(event_id)}"
        for event_id in sorted(expected.keys() | actual.keys())
        if expected.get(event_id) != actual.get(event_id)
    ])


def validate(source: sqlite3.Connection, target: psycopg.Connection) -> int:
    tables = read_source_schema(source)
    report = Validation()
    compare_structure(report, source, target, tables)
    for group, checks in SQL_CHECKS:
        print(f"\n{group}")
        for label, query in checks:
            try:
                with target.transaction():
                    violations = target.execute(query).fetchmany(3)
            except psycopg.Error as error:
                violations = [error]
            report.check(label, violations)
        if group == "Types and timestamps":
            compare_lifecycle_times(report, source, target)
    print(f"\n{report.total - report.failed}/{report.total} PostgreSQL checks passed.")
    return int(report.failed > 0)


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
            conninfo, connect_timeout=5, application_name="iba6151_snapshot_validation",
        ) as target:
            source.execute("BEGIN")
            target.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
            target.execute("SET LOCAL search_path = pg_catalog, public")
            target.execute("SET LOCAL TIME ZONE 'UTC'")
            target.execute("SET LOCAL statement_timeout = '15s'")
            return validate(source, target)
    except (sqlite3.Error, psycopg.Error, ValueError) as error:
        print(f"FAIL PostgreSQL validation: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
