#!/usr/bin/env python3
"""Verify PostgreSQL integrity rules against the imported project snapshot."""

from __future__ import annotations

import argparse
import sys
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from time import monotonic, sleep
from uuid import uuid4

import psycopg
from psycopg.conninfo import make_conninfo


Operation = Callable[[psycopg.Connection], None]


def check_error(error: psycopg.Error, sqlstate: str, constraint: str) -> None:
    result = error.sqlstate, error.diag.constraint_name
    if result != (sqlstate, constraint):
        raise AssertionError(f"Expected {(sqlstate, constraint)}, got {result}: {error}") from error


def run_case(
    connection: psycopg.Connection,
    name: str,
    operation: Operation,
    expected: tuple[str, str] | None = None,
    *,
    setup: Operation | None = None,
) -> None:
    with connection.transaction(force_rollback=True):
        if setup is not None:
            # Validate the fixture before attributing any error to the operation.
            setup(connection)
            connection.execute("SET CONSTRAINTS ALL IMMEDIATE")
            connection.execute("SET CONSTRAINTS ALL DEFERRED")

        try:
            operation(connection)
            connection.execute("SET CONSTRAINTS ALL IMMEDIATE")
        except psycopg.Error as error:
            if expected is None:
                raise AssertionError(f"{name}: expected success, got {error}") from error
            try:
                check_error(error, *expected)
            except AssertionError as mismatch:
                raise AssertionError(f"{name}: {mismatch}") from error
        else:
            if expected is not None:
                state, constraint = expected
                raise AssertionError(f"{name}: accepted, expected {state} {constraint}")

    result = " ".join(expected) if expected is not None else "accepted and rolled back"
    print(f"PASS {name} [{result}]")


def check_one(cursor: psycopg.Cursor) -> None:
    if cursor.rowcount != 1:
        raise AssertionError(f"Expected operation to affect one row, got {cursor.rowcount}")


def fixture(connection: psycopg.Connection, name: str, query: str, parameters: tuple = ()) -> tuple:
    row = connection.execute(query, parameters).fetchone()
    if row is None:
        raise AssertionError(f"Missing fixture: {name}. Import the integrated SQLite snapshot first.")
    return row


def lease_fact(connection, event_type, pack_id, item_id):
    check_one(connection.execute("""
        INSERT INTO public.lifecycle_event
            (event_id, battery_pack_id, lease_contract_item_id, event_type,
             actor_org_id, occurred_at, recorded_at, data_origin, evidence_ref)
        SELECT 'integrity-test/fact', %s, %s, %s, organization_id,
               '2050-01-01T09:00:00+08:00', '2050-01-01T09:00:00+08:00',
               'synthetic', 'integrity test'
        FROM public.organization ORDER BY organization_id LIMIT 1
        """, (pack_id, item_id, event_type)))


def fixture_pack(connection):
    pack_id, = fixture(connection, "verified, available pack", """
        SELECT pack_id FROM public.battery_pack
        WHERE pack_code = 'SIM-PACK-0014' AND current_owner_org_id IS NOT NULL
            AND ownership_status = 'verified' AND business_status = 'available'
        ORDER BY pack_id LIMIT 1
        """)
    return pack_id


def different_real_pack(connection, pack_id):
    other_pack_id, = fixture(connection, "different pack", """
        SELECT pack_id FROM public.battery_pack WHERE pack_id <> %s ORDER BY pack_id LIMIT 1
        """, (pack_id,))
    return other_pack_id


def check_lifecycle_targets(connection):
    item_id, real_pack = fixture(connection, "lease contract item", """
        SELECT lease_contract_item_id, pack_id FROM public.lease_contract_item
        ORDER BY lease_contract_item_id LIMIT 1
        """)
    other_pack = different_real_pack(connection, real_pack)
    cases = (
        ("1a dangling lifecycle pack", "registration", "integrity-test/missing-pack",
         None, "23503", "lifecycle_event_pack_fk"),
        ("1b dangling lifecycle lease item", "lease_out", real_pack,
         "integrity-test/missing-item", "23503", "lifecycle_event_lease_item_pack_fk"),
        ("1c lifecycle item from different pack", "lease_out", other_pack,
         item_id, "23503", "lifecycle_event_lease_item_pack_fk"),
        ("1d lease event missing lease item", "lease_out", real_pack,
         None, "23514", "lifecycle_event_lease_target_check"),
    )
    for name, event_type, pack_id, item, state, constraint in cases:
        run_case(connection, name,
                 lambda c: lease_fact(c, event_type, pack_id, item), (state, constraint))


def insert_member(connection, record_id, pack_id, unit_id, assessment_id,
                  occurrence, slot, joined_at, removed_at=None):
    check_one(connection.execute("""
        INSERT INTO public.battery_pack_unit
            (pack_unit_id, pack_id, unit_id, occurrence_no, assessment_id,
             position_code, joined_at, removed_at, join_reason, remove_reason,
             source_missing_reason, data_origin, recorded_at, source_ref)
        VALUES (%s, %s, %s, %s, %s, %s, %s, %s, 'integrity verification',
                CASE WHEN %s::timestamptz IS NOT NULL THEN 'integrity verification' END,
                'Test fixture has no source document', 'synthetic', '2050-01-10T00:00:00+08:00', 'integrity test')
        """, (record_id, pack_id, unit_id, occurrence, assessment_id,
              slot, joined_at, removed_at, removed_at)))


def check_members(connection):
    member_id, pack_id, start, slot, unit_id, assessment_id = fixture(connection, "active member", """
        SELECT pack_unit_id, pack_id, joined_at, position_code, unit_id, assessment_id
        FROM public.battery_pack_unit WHERE removed_at IS NULL ORDER BY pack_unit_id LIMIT 1
        """)
    spare_unit, spare_assessment = fixture(connection, "eligible spare cell", """
        SELECT a.unit_id, a.assessment_id
        FROM public.eligibility_assessment AS a
        WHERE a.status = 'final' AND a.final_purpose_id BETWEEN 1 AND 9
            AND NOT EXISTS (SELECT 1 FROM public.battery_pack_unit AS u WHERE u.unit_id = a.unit_id)
        ORDER BY a.assessment_id LIMIT 1
        """)
    draft_unit, draft_assessment = fixture(connection, "draft cell assessment", """
        SELECT unit_id, assessment_id FROM public.eligibility_assessment
        WHERE status = 'draft' ORDER BY assessment_id LIMIT 1
        """)
    other_pack = different_real_pack(connection, pack_id)
    run_case(connection, "2a same cell in overlapping packs",
             lambda c: insert_member(c, 9100001, other_pack, unit_id, assessment_id,
                                     50, "INTEGRITY-VERIFICATION", start),
             ("23P01", "battery_pack_unit_no_unit_overlap"))
    run_case(connection, "2b same position with overlapping cells",
             lambda c: insert_member(c, 9100001, pack_id, spare_unit, spare_assessment,
                                     1, slot, start),
             ("23P01", "battery_pack_unit_no_position_overlap"))

    def adjacent(c):
        start = "2050-01-01T00:00:00+08:00"
        boundary = "2050-01-02T00:00:00+08:00"
        insert_member(c, 9100001, pack_id, spare_unit, spare_assessment,
                      1, "INTEGRITY-VERIFICATION", start, boundary)
        insert_member(c, 9100002, pack_id, spare_unit, spare_assessment,
                      2, "INTEGRITY-VERIFICATION", boundary)

    run_case(connection, "2c adjacent installation intervals", adjacent)
    run_case(connection, "3a member reassigned to another cell's assessment",
             lambda c: check_one(c.execute("""
                UPDATE public.battery_pack_unit SET assessment_id = %s WHERE pack_unit_id = %s
                """, (spare_assessment, member_id))),
             ("23503", "battery_pack_unit_eligible_assessment_fkey"))
    run_case(connection, "3b member backed by its own draft assessment",
             lambda c: insert_member(c, 9100001, pack_id, draft_unit, draft_assessment,
                                     1, "INTEGRITY-VERIFICATION", start),
             ("23503", "battery_pack_unit_eligible_assessment_fkey"))
    run_case(connection, "3c downgrade a referenced assessment",
             lambda c: check_one(c.execute("""
                UPDATE public.eligibility_assessment
                SET status = 'draft', final_purpose_id = NULL, final_score = NULL
                WHERE assessment_id = %s
                """, (assessment_id,))),
             ("23503", "battery_pack_unit_eligible_assessment_fkey"))


def check_inspection_links(connection):
    linked_release, linked_inspection, cross_pack_inspection = fixture(
        connection, "linked evidence and an inspection from another pack", """
        SELECT ri.release_code, ri.inspection_code, other.inspection_code
        FROM public.service_release_inspection AS ri
        JOIN public.pack_inspection AS other ON other.pack_id <> ri.pack_id
        ORDER BY ri.release_code, ri.inspection_code, other.inspection_code LIMIT 1
        """)
    other_release, other_inspection = fixture(connection, "different composition in the same pack", """
        SELECT r.release_code, i.inspection_code
        FROM public.service_release AS r
        JOIN public.pack_inspection AS i ON i.pack_id = r.pack_id
                                        AND i.composition_as_of <> r.composition_as_of
        ORDER BY r.release_code, i.inspection_code LIMIT 1
        """)
    for name, release, inspection in (
        ("4a evidence from another pack", linked_release, cross_pack_inspection),
        ("4b evidence of a different composition", other_release, other_inspection),
    ):
        run_case(connection, name,
                 lambda c: check_one(c.execute("""
                    INSERT INTO public.service_release_inspection (release_code, inspection_code)
                    VALUES (%s, %s)
                    """, (release, inspection))),
                 ("23503", "service_release_inspection_inspection_fkey"))
    run_case(connection, "4c change the composition of a referenced release",
             lambda c: check_one(c.execute("""
                UPDATE public.service_release
                SET composition_as_of = composition_as_of - interval '1 second'
                WHERE release_code = %s
                """, (linked_release,))),
             ("23503", "service_release_inspection_release_fkey"))
    run_case(connection, "4d update an evidence link to another pack",
             lambda c: check_one(c.execute("""
                UPDATE public.service_release_inspection SET inspection_code = %s
                WHERE release_code = %s AND inspection_code = %s
                """, (cross_pack_inspection, linked_release, linked_inspection))),
             ("23503", "service_release_inspection_inspection_fkey"))


def add_contract(connection, contract_id, status="draft"):
    check_one(connection.execute("""
        INSERT INTO public.lease_contract
            (contract_id, contract_no, project_id, lessor_org_id, lessee_org_id,
             status, confirmed_at, data_origin, recorded_at, source_ref)
        SELECT %s, %s, project_id, lessor_org_id, lessee_org_id, %s,
               CASE WHEN %s = 'confirmed' THEN '2049-12-30T00:00:00+08:00'::timestamptz END,
               'synthetic', '2049-12-30T00:00:00+08:00', 'integrity test'
        FROM public.lease_contract WHERE contract_no = 'SIM-LC5-20261122-004'
        """, (contract_id, contract_id, status, status)))


def add_item(connection, contract_id, pack_id, start="2050-01-01", end="2050-01-04"):
    check_one(connection.execute("""
        INSERT INTO public.lease_contract_item
            (lease_contract_item_id, contract_id, pack_id, line_no,
             planned_start_at, planned_end_at, data_origin, recorded_at, source_ref)
        VALUES (%s, %s, %s, 1, %s, %s, 'synthetic',
                '2049-12-30T00:00:00+08:00', 'integrity test')
        """, (contract_id + "/item", contract_id, pack_id,
              start + "T00:00:00+08:00", end + "T00:00:00+08:00")))


def confirm_contract(connection, contract_id):
    check_one(connection.execute("""
        UPDATE public.lease_contract SET status = 'confirmed', confirmed_at = recorded_at
        WHERE contract_id = %s
        """, (contract_id,)))


def check_leases(connection):
    pack = fixture_pack(connection)
    candidate = "integrity-test/contract-a"
    other = "integrity-test/contract-b"
    no_item = ("23514", "lease_contract_with_uncancelled_item")
    overlap = ("23P01", "lease_contract_reservation_no_overlap")

    def confirmed_with_item(c):
        add_contract(c, candidate)
        add_item(c, candidate, pack)
        confirm_contract(c, candidate)

    run_case(connection, "5a create a confirmed contract with no item",
             lambda c: add_contract(c, candidate, "confirmed"), ("23514", "lease_contract_start_draft"))
    run_case(connection, "5b confirm a draft contract with no item",
             lambda c: confirm_contract(c, candidate), no_item,
             setup=lambda c: add_contract(c, candidate, "draft"))
    run_case(connection, "5c delete the last item",
             lambda c: check_one(c.execute(
                 "DELETE FROM public.lease_contract_item WHERE contract_id = %s", (candidate,),
             )), ("23514", "lease_item_draft_only"), setup=confirmed_with_item)
    run_case(connection, "5d cancel the last item",
             lambda c: check_one(c.execute("""
                UPDATE public.lease_contract_item SET cancelled_at = recorded_at, cancel_reason = 'integrity test'
                WHERE contract_id = %s
                """, (candidate,))), no_item, setup=confirmed_with_item)

    def make_reservations(c, start, status="confirmed"):
        confirmed_with_item(c)
        add_contract(c, other)
        add_item(c, other, pack, start=start, end="2050-01-06")
        if status == "confirmed":
            confirm_contract(c, other)

    run_case(connection, "6a overlapping confirmed contracts",
             lambda c: make_reservations(c, "2050-01-03"), overlap)
    run_case(connection, "6b confirm a draft that conflicts with a reservation",
             lambda c: confirm_contract(c, other), overlap,
             setup=lambda c: make_reservations(c, "2050-01-03", "draft"))
    run_case(connection, "6c overlapping draft allowed",
             lambda c: make_reservations(c, "2050-01-03", "draft"))
    run_case(connection, "6d adjacent confirmed reservations allowed",
             lambda c: make_reservations(c, "2050-01-04"))


def connect_for_test(conninfo: str) -> psycopg.Connection:
    return psycopg.connect(
        conninfo, autocommit=True, connect_timeout=5,
        options="-c statement_timeout=15000 -c lock_timeout=0",
        application_name="iba6151_integrity_verification",
    )


def wait_for_blocker(first, second_pid, result):
    deadline = monotonic() + 5
    while monotonic() < deadline:
        blockers, = first.execute("SELECT pg_blocking_pids(%s)", (second_pid,)).fetchone()
        if first.info.backend_pid in blockers:
            return
        if result.done():
            result.result()
            raise AssertionError("Second operation finished before waiting for the first")
        sleep(0.025)
    raise AssertionError("Second operation did not wait for the first")


def check_concurrent_leases(first, conninfo, *, explain=False, commit_first=False):
    token = "integrity-test/concurrent/" + uuid4().hex
    pack = fixture_pack(first)
    if explain:
        print(f"Two overlapping bookings request pack {pack}. Each starts in draft, adds its item, then confirms.")

    def reserve(c, contract_id, start):
        add_contract(c, contract_id)
        add_item(c, contract_id, pack, start=start, end="2050-01-06")
        confirm_contract(c, contract_id)
        c.execute("SET CONSTRAINTS ALL IMMEDIATE")

    def compete(second):
        try:
            with second.transaction(force_rollback=True):
                second.execute("SET TRANSACTION ISOLATION LEVEL READ COMMITTED")
                reserve(second, token + "-second", "2050-01-03")
        except psycopg.Error as error:
            if not commit_first:
                raise
            check_error(error, "23P01", "lease_contract_reservation_no_overlap")
        else:
            if commit_first:
                raise AssertionError("Second overlapping confirmation was accepted")

    with connect_for_test(conninfo) as second, ThreadPoolExecutor(max_workers=1) as pool:
        with first.transaction(force_rollback=not commit_first):
            first.execute("SET TRANSACTION ISOLATION LEVEL READ COMMITTED")
            reserve(first, token + "-first", "2050-01-01")
            result = pool.submit(compete, second)
            wait_for_blocker(first, second.info.backend_pid, result)
        result.result(timeout=15)
    if commit_first:
        print(f"PASS 6e overlapping confirmations: A committed {token}-first; B waited and was rejected [23P01]")
    else:
        print("PASS 6e overlapping confirmations: B waited; A rolled back and B then confirmed and rolled back")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    destination = parser.add_mutually_exclusive_group(required=True)
    destination.add_argument(
        "-d", "--database",
        help="Name of the disposable database (uses libpq PG* connection settings)",
    )
    destination.add_argument("--database-url", help="libpq connection string for the disposable database")
    args = parser.parse_args()
    if not (args.database or args.database_url):
        parser.error("provide a non-empty test database name or connection string")

    try:
        conninfo = args.database_url if args.database_url is not None else make_conninfo(dbname=args.database)
        with connect_for_test(conninfo) as connection:
            print(f"Verifying {connection.info.dbname}")
            check_lifecycle_targets(connection)
            check_members(connection)
            check_inspection_links(connection)
            check_leases(connection)
            check_concurrent_leases(connection, conninfo)
    except (AssertionError, psycopg.Error, TimeoutError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1
    print("All six integrity categories passed, including the two-session reservation test.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
