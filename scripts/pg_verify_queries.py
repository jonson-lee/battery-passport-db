#!/usr/bin/env python3
"""Run q01–q06 and check their default results against the integrated snapshot."""

import argparse
import sys
from datetime import datetime, timedelta
from pathlib import Path

import psycopg
from psycopg.conninfo import make_conninfo
from psycopg.rows import dict_row


QUERY_DIR = Path(__file__).resolve().parents[1] / "sql" / "postgres" / "queries"


def expect(actual, expected) -> None:
    if actual != expected:
        raise AssertionError(f"expected {expected!r}, got {actual!r}")


def check_q01(rows) -> None:
    expect(len(rows), 1)
    row = rows[0]
    expect(
        (row["unit_serial"], row["unit_data_origin"], row["test_id"], row["match_group"],
         row["assessment_id"], row["purpose_code"], row["final_score"], row["pack_code"],
         row["position_code"], row["contract_no"], row["item_status"], row["handover_release_code"]),
        ("SIM-SN-000681", "synthetic", "SIM-TEST-000605", 2, 605, "P04", 100, "SIM-PACK-0007",
         "SLOT-01", "SIM-LC5-20261122-001", "returned", "SIM-REL-00177"),
    )
    expect([source["source_name"] for source in row["source_records"]], ["Synthetic Asset Register 07"])
    expect(row["actual_handover_at"], datetime.fromisoformat("2026-11-20T13:00:00+08:00"))
    expect(row["superseded_return_at"], datetime.fromisoformat("2026-11-21T08:55:00+08:00"))
    expect(row["actual_return_at"], datetime.fromisoformat("2026-11-21T09:00:00+08:00"))


def check_q02(rows) -> None:
    expect(
        [(row["purpose_code"], row["eligibility_status"], row["unit_count"]) for row in rows],
        [("P04", "eligible", 248), ("P04", "rejected", 502), ("P04", "pending_review", 250)],
    )


def check_q03(rows) -> None:
    expect([(row["position_code"], row["pack_unit_id"]) for row in rows], [
        ("SLOT-01", 75), ("SLOT-02", 642), ("SLOT-03", 77), ("SLOT-04", 78),
    ])
    for row in rows:
        expect(
            (row["pack_code"], row["release_code"], row["release_composition_matches_snapshot"]),
            ("SIM-PACK-0020", "SIM-REL-00164", True),
        )
        expect(
            [(inspection["inspection_code"], inspection["result"]) for inspection in row["inspection_evidence"]],
            [("SIM-INSP-00160", "pass")],
        )


def check_q04(rows) -> None:
    expect(
        [(row["pack_code"], row["due_status"], row["time_to_due"]) for row in rows],
        [
            ("SIM-PACK-0015", "overdue", -timedelta(hours=2)),
            ("SIM-PACK-0012", "due_within_window", timedelta(hours=20)),
            ("SIM-PACK-0010", "due_within_window", timedelta(hours=30)),
            ("SIM-PACK-0011", "due_within_window", timedelta(hours=30)),
        ],
    )


def check_q05(rows) -> None:
    expect(len(rows), 23)
    expect([row["pack_code"] for row in rows if row["execution_status"] == "in_progress"], ["SIM-PACK-0008"])
    expect(sum(row["execution_status"] == "completed" for row in rows), 22)
    expect(sum(row["demo_next_due_at"] is not None for row in rows), 5)
    expect(
        [row["demo_next_due_at"] for row in rows if row["pack_code"] == "SIM-PACK-0007"],
        [datetime.fromisoformat("2026-12-20T07:52:00+08:00")],
    )


def check_q06(rows) -> None:
    expect(
        [(row["serial_number"], row["event_no"], row["event_type"], row["elapsed_since_previous"]) for row in rows],
        [
            ("SIM-SN-000012", 1, "registration", None),
            ("SIM-SN-000012", 2, "ownership_transfer", timedelta(days=43, hours=4)),
            ("SIM-SN-000012", 3, "correction", timedelta(days=17, hours=22)),
        ],
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    destination = parser.add_mutually_exclusive_group(required=True)
    destination.add_argument("-d", "--database", help="PostgreSQL database name (uses PG* settings)")
    destination.add_argument("--database-url", help="PostgreSQL libpq connection string")
    args = parser.parse_args()
    if not (args.database or args.database_url):
        parser.error("provide a non-empty database name or connection string")

    checks = (check_q01, check_q02, check_q03, check_q04, check_q05, check_q06)
    files = sorted(QUERY_DIR.glob("q0[1-6]_*.sql"))
    if [path.name[:3] for path in files] != [f"q{i:02d}" for i in range(1, len(checks) + 1)]:
        print("FAIL: expected exactly one SQL file for each of q01–q06.", file=sys.stderr)
        return 1

    try:
        conninfo = args.database_url or make_conninfo(dbname=args.database)
        with psycopg.connect(conninfo, row_factory=dict_row, connect_timeout=5) as connection:
            connection.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
            connection.execute("SET LOCAL statement_timeout = '15s'")
            for path, check in zip(files, checks):
                try:
                    rows = connection.execute(path.read_text(encoding="utf-8")).fetchall()
                    check(rows)
                except (AssertionError, KeyError, psycopg.Error) as error:
                    print(f"FAIL {path.name}: {error}", file=sys.stderr)
                    return 1
                print(f"PASS {path.name}: {len(rows)} rows, expected values match")
    except (OSError, psycopg.Error) as error:
        print(f"FAIL demo queries: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
