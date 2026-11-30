#!/usr/bin/env python3
"""Check ownership and composition protection against actual lease periods."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import timedelta
from uuid import uuid4

from psycopg.conninfo import make_conninfo
import psycopg

from pg_test_lease_events import append_fact, find_booking, handover
from pg_verify_integrity import check_error, check_one, connect_for_test, fixture, run_case, wait_for_blocker


def current_member(db, pack):
    return fixture(db, 'current installation', """
        SELECT pack_unit_id FROM public.battery_pack_unit
        WHERE pack_id=%s AND removed_at IS NULL ORDER BY pack_unit_id LIMIT 1
        """, (pack,))[0]


def add_member(db, pack, joined, removed=None, slot='R3-TEST-SLOT'):
    check_one(db.execute("""
        INSERT INTO public.battery_pack_unit
            (pack_unit_id,pack_id,unit_id,assessment_id,occurrence_no,position_code,joined_at,removed_at,
             join_reason,remove_reason,source_missing_reason,data_origin,recorded_at,source_ref)
        SELECT 94100001,%s,a.unit_id,a.assessment_id,1,%s,%s,%s,'installation',%s,
               'historical source unavailable','synthetic',%s,'occupancy test'
        FROM public.eligibility_assessment a
        WHERE a.status='final' AND a.final_purpose_id BETWEEN 1 AND 9
          AND NOT EXISTS (SELECT FROM public.battery_pack_unit m WHERE m.unit_id=a.unit_id)
        ORDER BY a.assessment_id LIMIT 1
        """, (pack, slot, joined, removed, 'removal' if removed else None, joined)))


def change_owner(db, pack):
    check_one(db.execute("""
        UPDATE public.battery_pack p SET current_owner_org_id=(
            SELECT organization_id FROM public.organization WHERE organization_id<>p.current_owner_org_id
            ORDER BY organization_id LIMIT 1
        ) WHERE pack_id=%s
        """, (pack,)))


def set_removal(db, member, removed, reason):
    check_one(db.execute("""
        UPDATE public.battery_pack_unit SET removed_at=%s,remove_reason=%s,source_missing_reason=%s
        WHERE pack_unit_id=%s
        """, (removed, reason, reason, member)))


def check_writes(db, candidate):
    active = find_booking(db, 'SIM-PACK-0010', 'on_lease')
    returned = find_booking(db, 'SIM-PACK-0007', 'returned')
    member = current_member(db, active.pack)
    ended = fixture(db, 'effective corrected return', """
        SELECT actual_return_at FROM public.lease_item_state_as_of('infinity') WHERE lease_contract_item_id=%s
        """, (returned.item,))[0]
    immutable = ('23514', 'occupied_pack_membership_immutable')
    owner = ('23514', 'occupied_pack_owner_immutable')
    boundaries = ('23514', 'lease_period_keeps_composition')

    run_case(db, 'open actual rental freezes pack ownership', lambda c: change_owner(c, active.pack), owner)
    run_case(db, 'open rental freezes verification status', lambda c: c.execute(
        "UPDATE public.battery_pack SET ownership_status='disputed' WHERE pack_id=%s", (active.pack,)), owner)

    def change_after_return(c):
        append_fact(c, active, 'lease_return', occurred=active.end)
        change_owner(c, active.pack)
    run_case(db, 'ownership can change after actual return', change_after_return)
    def change_before_dated_return(c):
        future = c.execute("SELECT statement_timestamp() + interval '1 day'").fetchone()[0]
        append_fact(c, active, 'lease_return', occurred=future)
        c.execute('SET CONSTRAINTS ALL IMMEDIATE')
        change_owner(c, active.pack)
    run_case(db, 'future-dated return does not release current ownership', change_before_dated_return, owner)

    def backdate_owner_conflict(c):
        handover(c, candidate)
        old = append_fact(c, candidate, 'lease_return', occurred=candidate.end)
        c.execute('SET CONSTRAINTS ALL IMMEDIATE')
        c.execute('SET CONSTRAINTS ALL DEFERRED')
        change_owner(c, candidate.pack)
        future = c.execute("SELECT statement_timestamp() + interval '1 day'").fetchone()[0]
        append_fact(c, candidate, 'lease_return', occurred=future, prior=old)
    run_case(db, 'return correction cannot place current owner inside another lessor’s rental',
             backdate_owner_conflict, ('23514','occupied_pack_verified_lessor'))

    def zero_duration(c):
        handover(c, candidate)
        append_fact(c, candidate, 'lease_return', occurred=candidate.start)
        c.execute('SET CONSTRAINTS ALL IMMEDIATE')
        count = c.execute('SELECT count(*) FROM public.pack_actual_occupancy(%s) WHERE lease_item=%s',
                          (candidate.pack, candidate.item)).fetchone()[0]
        assert count == 0, 'A simultaneous handover and return must have an empty occupation interval'
        change_owner(c, candidate.pack)
    run_case(db, 'simultaneous handover and return create an empty actual interval', zero_duration)

    run_case(db, 'open rental rejects adding a member', lambda c: add_member(c, active.pack, active.end), immutable)
    run_case(db, 'open rental rejects member deletion', lambda c: c.execute(
        'DELETE FROM public.battery_pack_unit WHERE pack_unit_id=%s', (member,)), immutable)
    run_case(db, 'historical position cannot be reassigned', lambda c: c.execute(
        "UPDATE public.battery_pack_unit SET position_code='REASSIGNED' WHERE pack_unit_id=%s", (member,)), immutable)
    run_case(db, 'removal during an overdue open rental', lambda c: set_removal(
        c, member, active.end + timedelta(hours=1), 'verification'), immutable)
    run_case(db, 'source note can be amended on an occupied member', lambda c: c.execute(
        "UPDATE public.battery_pack_unit SET source_ref='new provenance' WHERE pack_unit_id=%s", (member,)))
    run_case(db, 'earlier installation amendment leaves occupied interval unchanged', lambda c: c.execute(
        "UPDATE public.battery_pack_unit SET joined_at=joined_at - interval '1 second' WHERE pack_unit_id=%s", (member,)))

    def move(c, new_pack, moving_member):
        c.execute("""
            UPDATE public.battery_pack_unit SET pack_id=%s, position_code='R3-MOVED',
                   added_by_job_code=NULL, added_by_maintenance_id=NULL, source_missing_reason='verification'
            WHERE pack_unit_id=%s
            """, (new_pack, moving_member))
    run_case(db, 'moving a member protects the source pack', lambda c: move(c, candidate.pack, member), immutable)
    run_case(db, 'moving a member protects the destination pack',
             lambda c: move(c, active.pack, current_member(c, candidate.pack)), immutable)
    run_case(db, 'member insertion at the exact return boundary', lambda c: add_member(c, returned.pack, ended))
    run_case(db, 'retroactive change during a closed rental', lambda c: add_member(
        c, returned.pack, ended - timedelta(seconds=1), ended), immutable)

    def replace_at_return(c):
        old = current_member(c, returned.pack)
        slot = c.execute('SELECT position_code FROM public.battery_pack_unit WHERE pack_unit_id=%s',
                         (old,)).fetchone()[0]
        set_removal(c, old, ended, 'reported replacement')
        add_member(c, returned.pack, ended, slot=slot)
    run_case(db, 'same-transaction removal and replacement in one slot at return', replace_at_return)

    def future_replacement_before_handover(c):
        add_member(c, candidate.pack, candidate.start + timedelta(hours=1), candidate.start + timedelta(hours=2))
        handover(c, candidate)
    run_case(db, 'handover cannot span a known future member change', future_replacement_before_handover, boundaries)

    def late_correction(c):
        handover(c, candidate)
        old = append_fact(c, candidate, 'lease_return', occurred=candidate.end)
        c.execute('SET CONSTRAINTS ALL IMMEDIATE')
        c.execute('SET CONSTRAINTS ALL DEFERRED')
        add_member(c, candidate.pack, candidate.end)
        append_fact(c, candidate, 'lease_return', occurred=candidate.end + timedelta(hours=1), prior=old)
    run_case(db, 'return correction cannot extend across a recorded replacement', late_correction, boundaries)


def concurrency(first, conninfo, candidate):
    member = current_member(first, candidate.pack)
    old_missing, = fixture(first, 'original source reason', """
        SELECT source_missing_reason FROM public.battery_pack_unit WHERE pack_unit_id=%s
        """, (member,))
    reason = 'occupancy-test/' + uuid4().hex

    def try_handover(second):
        try:
            with second.transaction(force_rollback=True):
                handover(second, candidate)
                second.execute('SET CONSTRAINTS ALL IMMEDIATE')
        except psycopg.Error as error:
            check_error(error, '23514', 'lease_period_keeps_composition')
        else:
            raise AssertionError('Handover ignored a concurrently committed member removal')

    def try_installation(second):
        with second.transaction(force_rollback=True):
            add_member(second, candidate.pack, candidate.start + timedelta(hours=1))
            second.execute('SET CONSTRAINTS ALL IMMEDIATE')

    with connect_for_test(conninfo) as second, ThreadPoolExecutor(max_workers=1) as worker:
        try:
            with first.transaction():
                set_removal(first, member, candidate.start + timedelta(hours=3), reason)
                result = worker.submit(try_handover, second)
                wait_for_blocker(first, second.info.backend_pid, result)
            result.result(timeout=15)
        finally:
            # Restore only this run's edit. No committed lease history is erased.
            first.execute("""
                UPDATE public.battery_pack_unit SET removed_at=NULL, remove_reason=NULL, source_missing_reason=%s
                WHERE pack_unit_id=%s AND remove_reason=%s
                """, (old_missing, member, reason))
        print('PASS concurrent replacement committed; waiting handover rejected')
        with first.transaction(force_rollback=True):
            handover(first, candidate)
            first.execute('SET CONSTRAINTS ALL IMMEDIATE')
            result = worker.submit(try_installation, second)
            wait_for_blocker(first, second.info.backend_pid, result)
        result.result(timeout=15)
        print('PASS concurrent handover rolled back; waiting installation accepted and rolled back')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    destination = parser.add_mutually_exclusive_group(required=True)
    destination.add_argument('--database-url')
    destination.add_argument('-d', '--database')
    args = parser.parse_args()
    conninfo = args.database_url or make_conninfo(dbname=args.database)
    with connect_for_test(conninfo) as db:
        candidate = find_booking(db, 'SIM-PACK-0014', 'reserved')
        check_writes(db, candidate)
        concurrency(db, conninfo, candidate)


if __name__ == '__main__':
    main()
