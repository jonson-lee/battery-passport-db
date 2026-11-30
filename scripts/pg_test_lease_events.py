#!/usr/bin/env python3
"""Verify lease fact writes. --commit-race leaves a handover in a disposable database."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, replace
from datetime import datetime, timedelta
from uuid import uuid4

import psycopg
from psycopg.conninfo import make_conninfo

from pg_verify_integrity import check_error, connect_for_test, fixture, run_case, wait_for_blocker


@dataclass(frozen=True)
class Booking:
    item: str
    pack: str
    permission: str
    start: datetime
    end: datetime


def find_booking(c, code, status):
    return Booking(*fixture(c, code, """
        SELECT i.lease_contract_item_id, i.pack_id, gate.latest_release_code,
               i.planned_start_at, i.planned_end_at
        FROM public.v_part5_item_state i
        JOIN public.v_part5_pack_rental_gate gate USING (pack_id)
        WHERE gate.pack_code = %s AND i.item_status = %s LIMIT 1
        """, (code, status)))


def append_fact(c, booking, kind='lease_out', *, occurred=None, prior=None, notes='test',
                permission=None, parent=True, detail=True, detail_first=False):
    key = 'lease-fact-test/' + uuid4().hex
    occurred = occurred or booking.start

    def insert_detail():
        c.execute("""
            INSERT INTO public.lease_event_detail
                (event_id, release_code, recorded_by, notes, supersedes_event_id)
            VALUES (%s, %s, 'database test', %s, %s)
            """, (key, permission, notes, prior))

    if detail_first and detail:
        insert_detail()
    if parent:
        c.execute("""
            INSERT INTO public.lifecycle_event
                (event_id, battery_pack_id, lease_contract_item_id, event_type, actor_org_id,
                 occurred_at, recorded_at, data_origin, evidence_ref)
            SELECT %s, %s, %s, %s, c.lessor_org_id, %s, %s, 'synthetic', 'lease fact test'
            FROM public.lease_contract_item i JOIN public.lease_contract c USING (contract_id)
            WHERE i.lease_contract_item_id = %s
            """, (key, booking.pack, booking.item, kind, occurred,
                  occurred + timedelta(hours=2), booking.item))
    if not detail_first and detail:
        insert_detail()
    return key


def handover(c, b, **fields):
    return append_fact(c, b, permission=b.permission, **fields)


def later_booking(c, b):
    """Make an adjacent confirmed plan for the same pack with the same project and parties."""
    token = 'lease-fact-booking/' + uuid4().hex
    start = b.end + timedelta(days=10)
    end = start + timedelta(days=2)
    booking_at = start - timedelta(days=2)
    c.execute("""
        INSERT INTO public.lease_contract
            (contract_id, contract_no, project_id, lessor_org_id, lessee_org_id, status,
             confirmed_at, data_origin, recorded_at, source_ref)
        SELECT %s, %s, c.project_id, c.lessor_org_id, c.lessee_org_id, 'draft',
               NULL, 'synthetic', %s, 'lease fact test'
        FROM public.lease_contract_item i JOIN public.lease_contract c USING (contract_id)
        WHERE i.lease_contract_item_id = %s
        """, (token, token, booking_at, b.item))
    c.execute("""
        INSERT INTO public.lease_contract_item
            (lease_contract_item_id, contract_id, pack_id, line_no, planned_start_at,
             planned_end_at, data_origin, recorded_at, source_ref)
        VALUES (%s, %s, %s, 1, %s, %s, 'synthetic', %s, 'lease fact test')
        """, (token, token, b.pack, start, end, start - timedelta(days=2)))
    c.execute("UPDATE public.lease_contract SET status='confirmed', confirmed_at=%s WHERE contract_id=%s",
              (booking_at, token))
    return replace(b, item=token, start=start, end=end)


def verify(c, candidate):
    occupied = find_booking(c, 'SIM-PACK-0015', 'reserved')
    returned = find_booking(c, 'SIM-PACK-0007', 'returned')

    def negative(name, operation, constraint, state='23514'):
        run_case(c, name, operation, (state, constraint))

    run_case(c, 'handover, parent written first', lambda db: handover(db, candidate))
    run_case(c, 'handover, detail written first', lambda db: handover(db, candidate, detail_first=True))
    negative('missing detail', lambda db: handover(db, candidate, detail=False), 'lease_event_required_pair')
    negative('detail on a non-lease event', lambda db: db.execute("""
        INSERT INTO public.lease_event_detail (event_id, recorded_by)
        SELECT event_id, 'test' FROM public.lifecycle_event WHERE event_type = 'registration' LIMIT 1
        """), 'lease_event_required_pair')
    negative('handover without permission', lambda db: append_fact(db, candidate), 'lease_handover_release_evidence')
    negative('permission for another pack', lambda db: append_fact(db, candidate, permission=occupied.permission),
             'lease_handover_release_evidence')
    negative('handover at excluded plan end', lambda db: handover(db, candidate, occurred=candidate.end),
             'lease_handover_within_plan')
    negative('return with no preceding handover',
             lambda db: append_fact(db, candidate, 'lease_return', occurred=candidate.end), 'lease_event_return_order')
    negative('overdue actual occupation blocks a new handover', lambda db: handover(db, occupied),
             'lease_actual_occupancy_no_overlap', '23P01')
    negative('new lease after return requires fresh review', lambda db: handover(db, later_booking(db, returned)),
             'lease_handover_review_after_return')
    negative('closed contract rejects another original fact', lambda db: handover(db, returned),
             'lease_event_contract_and_time')
    active = find_booking(c, 'SIM-PACK-0012', 'on_lease')

    def close(db, booking):
        db.execute("""
            UPDATE public.lease_contract SET status='closed', closed_at=%s
            WHERE contract_id=(SELECT contract_id FROM public.lease_contract_item WHERE lease_contract_item_id=%s)
            """, (booking.end + timedelta(hours=3), booking.item))

    def return_and_close(db, detail_first):
        append_fact(db, active, 'lease_return', occurred=active.end, detail_first=detail_first)
        close(db, active)
    for detail_first in (False, True):
        order = 'detail first' if detail_first else 'parent first'
        run_case(c, 'final return then close in one transaction, ' + order,
                 lambda db: return_and_close(db, detail_first))

    def incomplete_at_close(db):
        event = append_fact(db, active, 'lease_return', occurred=active.end, detail=False)
        close(db, active)
        db.execute("INSERT INTO public.lease_event_detail (event_id,recorded_by) VALUES (%s,'test')", (event,))
    negative('cannot close with an incomplete final return', incomplete_at_close, 'lease_contract_completion')

    negative('cancel reason without cancel time', lambda db: db.execute(
        "UPDATE public.lease_contract_item SET cancel_reason='mistake' WHERE lease_contract_item_id=%s",
        (candidate.item,)), 'lease_contract_item_cancellation_check')

    def unavailable(db):
        db.execute("UPDATE public.battery_pack SET business_status='restricted', status_reason='repair' WHERE pack_id=%s",
                   (candidate.pack,))
        handover(db, candidate)
    negative('unavailable pack', unavailable, 'lease_handover_owner_status')

    def changed_composition(db):
        db.execute("""
            UPDATE public.battery_pack_unit SET joined_at=%s
            WHERE pack_unit_id=(SELECT min(pack_unit_id) FROM public.battery_pack_unit WHERE pack_id=%s)
            """, (candidate.start - timedelta(hours=1), candidate.pack))
        handover(db, candidate)
    negative('composition changed after inspection', changed_composition, 'lease_handover_composition')

    def restricted_without_notes(db):
        db.execute("UPDATE public.service_release SET use_restrictions='review conditions' WHERE release_code=%s",
                   (candidate.permission,))
        handover(db, candidate, notes='')
    negative('restrictions require a recorded review', restricted_without_notes, 'lease_handover_release_evidence')

    def superseding_rejection(db):
        db.execute("""
            INSERT INTO public.service_release
                (release_code,pack_id,responsible_org_id,purpose_id,purpose_basis_version,
                 decided_at,composition_as_of,decision_result,decision_reason,data_origin,recorded_at,source_ref)
            SELECT 'SIM-REL-99990',pack_id,responsible_org_id,purpose_id,purpose_basis_version,%s,composition_as_of,
                   'rejected','new evidence','synthetic',%s,'lease fact test'
            FROM public.service_release WHERE release_code=%s
            """, (candidate.start, candidate.start, candidate.permission))
        handover(db, candidate)
    negative('later rejection supersedes earlier permission', superseding_rejection, 'lease_handover_release_evidence')

    def two_out(db):
        handover(db, candidate)
        handover(db, candidate, occurred=candidate.start + timedelta(hours=1))
    negative('unlinked duplicate handover', two_out, 'lease_event_unique_effective_fact')

    def take_and_return(db, notes):
        handover(db, candidate)
        db.execute("SET CONSTRAINTS ALL IMMEDIATE")
        db.execute("SET CONSTRAINTS ALL DEFERRED")
        # Operational status may have changed since the handover.
        db.execute("UPDATE public.battery_pack SET business_status='in_maintenance', status_reason='diagnosis' WHERE pack_id=%s",
                   (candidate.pack,))
        append_fact(db, candidate, 'lease_return', occurred=candidate.start + timedelta(hours=4), notes=notes)
    negative('early return without reason', lambda db: take_and_return(db, ''), 'lease_early_return_reason')
    run_case(c, 'return after operational status changed', lambda db: take_and_return(db, 'early return for repair'))

    old, = fixture(c, 'effective return on closed contract', """
        SELECT d.event_id FROM public.lease_event_detail d JOIN public.lifecycle_event e USING(event_id)
        WHERE e.lease_contract_item_id=%s AND e.event_type='lease_return' AND d.supersedes_event_id IS NOT NULL
        """, (returned.item,))
    run_case(c, 'append correction to closed contract',
             lambda db: append_fact(db, returned, 'lease_return', occurred=returned.end, prior=old))
    negative('correction changes item and type', lambda db: handover(db, candidate, prior=old),
             'lease_event_correction_identity')
    negative('editing a recorded lease fact', lambda db: db.execute(
        "UPDATE public.lifecycle_event SET evidence_ref='rewrite' WHERE event_id=%s", (old,)), 'lease_history_append_only')
    negative('deleting a recorded detail', lambda db: db.execute(
        "DELETE FROM public.lease_event_detail WHERE event_id=%s", (old,)), 'lease_history_append_only')


def verify_rerental(db, booking):
    """Return one pack, re-inspect and release it, then hand it to a second booking."""
    with db.transaction(force_rollback=True):
        handover(db, booking)
        first_return = append_fact(db, booking, 'lease_return', occurred=booking.end)
        inspected = booking.end + timedelta(hours=3)
        decided = inspected + timedelta(hours=1)
        db.execute("""
            INSERT INTO public.pack_inspection
                (inspection_code, pack_id, inspector_org_id, inspected_at, composition_as_of,
                 method_ref, method_version, observation_summary, inspection_result, report_ref,
                 requirements_snapshot_or_ref, data_origin, recorded_at, source_ref)
            SELECT 'SIM-INSP-99991', pack_id, responsible_org_id, %s, %s, 'return inspection',
                   'v1', 'all positions inspected', 'pass', 'return-test-report',
                   'return-test-requirements', 'synthetic', %s, 'lease fact test'
            FROM public.service_release WHERE release_code=%s
            """, (inspected, inspected, inspected, booking.permission))
        new_permission = 'SIM-REL-99991'
        db.execute("""
            INSERT INTO public.service_release
                (release_code, pack_id, responsible_org_id, purpose_id, purpose_basis_version,
                 decided_at, composition_as_of, decision_result, decision_reason, data_origin, recorded_at, source_ref)
            SELECT %s, pack_id, responsible_org_id, purpose_id, purpose_basis_version, %s, %s,
                   'allowed', 'post-return inspection passed', 'synthetic', %s, 'lease fact test'
            FROM public.service_release WHERE release_code=%s
            """, (new_permission, decided, inspected, decided, booking.permission))
        db.execute("""
            INSERT INTO public.service_release_inspection (release_code,inspection_code)
            VALUES (%s,'SIM-INSP-99991')
            """, (new_permission,))
        second = replace(later_booking(db, booking), permission=new_permission)
        handover(db, second)
        db.execute('SET CONSTRAINTS ALL IMMEDIATE')
        db.execute('SET CONSTRAINTS ALL DEFERRED')
        print('PASS new inspection and same-purpose release permit a second actual handover [rolled back]')

        run_case(db, 'return correction extends first occupancy into the second rental',
                 lambda c: append_fact(c, booking, 'lease_return', prior=first_return,
                                       occurred=second.start + timedelta(minutes=1)),
                 ('23P01', 'lease_actual_occupancy_no_overlap'))


def race(first, conninfo, booked, commit_first):
    competing = booked
    if commit_first:
        # Distinct bookings demonstrate overlapping physical occupancy. Both the
        # extra formal booking and the winning handover belong on a one-use clone.
        with first.transaction():
            competing = later_booking(first, booked)

    def second_handover(second):
        try:
            with second.transaction(force_rollback=True):
                second.execute('SET TRANSACTION ISOLATION LEVEL READ COMMITTED')
                handover(second, competing)
                second.execute('SET CONSTRAINTS ALL IMMEDIATE')
        except psycopg.Error as error:
            if not commit_first:
                raise
            check_error(error, '23P01', 'lease_actual_occupancy_no_overlap')
        else:
            if commit_first:
                raise AssertionError('Two actual handovers for overlapping periods were accepted')

    with connect_for_test(conninfo) as second, ThreadPoolExecutor(max_workers=1) as worker:
        with first.transaction(force_rollback=not commit_first):
            first.execute('SET TRANSACTION ISOLATION LEVEL READ COMMITTED')
            handover(first, booked)
            first.execute('SET CONSTRAINTS ALL IMMEDIATE')
            result = worker.submit(second_handover, second)
            wait_for_blocker(first, second.info.backend_pid, result)
        result.result(timeout=15)
    print('PASS concurrent actual handovers: B waited; ' +
          ('A committed, B rejected with 23P01' if commit_first else 'A rolled back, B accepted and rolled back'))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument('--database-url')
    group.add_argument('-d', '--database')
    parser.add_argument('--commit-race', action='store_true', help='commit the winning fact in a disposable clone')
    args = parser.parse_args()
    conninfo = args.database_url or make_conninfo(dbname=args.database)
    with connect_for_test(conninfo) as connection:
        candidate = find_booking(connection, 'SIM-PACK-0014', 'reserved')
        verify(connection, candidate)
        verify_rerental(connection, candidate)
        race(connection, conninfo, candidate, args.commit_race)


if __name__ == '__main__':
    main()
