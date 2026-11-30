#!/usr/bin/env python3
"""Check formal contract terms and racing draft edits against the integrated snapshot."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import timedelta

import psycopg
from psycopg.conninfo import make_conninfo

from pg_verify_integrity import check_error, check_one, connect_for_test, run_case, wait_for_blocker


# Each example addresses exactly one known fixture. Transactions always roll back.
CONTRACT = 'UPDATE public.lease_contract SET {} WHERE contract_no=%s'
ITEM = '''UPDATE public.lease_contract_item SET {} WHERE line_no=%s AND contract_id=(
    SELECT contract_id FROM public.lease_contract WHERE contract_no=%s)'''


def verify_terms(c):
    prefix = 'SIM-LC5-20261122-'

    def check(name, statement, parameters, expected=None):
        run_case(c, name, lambda db: check_one(db.execute(statement, parameters)),
                 ('23514', expected) if expected else None)

    check('draft plan can be amended', ITEM.format("planned_end_at=planned_end_at + interval '1 hour'"),
          (1, prefix+'006'))
    check('cannot return formal contract to draft', CONTRACT.format("status='draft',confirmed_at=NULL"),
          (prefix+'004',), 'lease_contract_state_transition')
    check('formal contract number is frozen', CONTRACT.format("contract_no=contract_no || '-changed'"),
          (prefix+'004',), 'lease_contract_terms_frozen')
    check('formal confirmation time is frozen', CONTRACT.format("confirmed_at=confirmed_at + interval '1 minute'"),
          (prefix+'004',), 'lease_contract_terms_frozen')
    check('closed time is frozen', CONTRACT.format("closed_at=closed_at + interval '1 minute'"),
          (prefix+'001',), 'lease_contract_terminal_frozen')
    check('formal contract cannot be deleted', 'DELETE FROM public.lease_contract WHERE contract_no=%s',
          (prefix+'004',), 'lease_contract_formal_delete')
    check('cannot cancel a fulfilled contract', CONTRACT.format(
        "status='cancelled',cancelled_at='2026-11-24 17:00+08',cancel_reason='request'"),
        (prefix+'002',), 'lease_contract_used_cancellation')
    check('cannot close while packs remain on lease', CONTRACT.format(
        "status='closed',closed_at='2026-11-24 17:00+08'"), (prefix+'002',), 'lease_contract_completion')
    check('cannot close an unperformed booking', CONTRACT.format(
        "status='closed',closed_at='2026-11-24 17:00+08'"), (prefix+'004',), 'lease_contract_completion')
    check('can cancel an unperformed booking', CONTRACT.format(
        "status='cancelled',cancelled_at='2026-11-22 13:00+08',cancel_reason='client withdrew'"), (prefix+'004',))
    check('cannot alter a formal planned interval', ITEM.format("planned_end_at=planned_end_at+interval '1 hour'"),
          (1, prefix+'004'), 'lease_item_terms_frozen')
    check('cannot rewrite a cancelled line reason', ITEM.format("cancel_reason='replaced reason'"),
          (2, prefix+'003'), 'lease_item_cancellation_frozen')
    check('cannot cancel handed-over line', ITEM.format("cancelled_at='2026-11-24 17:00+08',cancel_reason='test'"),
          (1, prefix+'002'), 'lease_item_used_cancellation')
    check('cannot attach an extra line after confirmation', '''INSERT INTO public.lease_contract_item
        (lease_contract_item_id,contract_id,pack_id,line_no,planned_start_at,planned_end_at,data_origin,recorded_at,source_ref)
        SELECT 'formal-terms-extra',i.contract_id,i.pack_id,999,i.planned_start_at,i.planned_end_at,'synthetic',i.recorded_at,'test'
        FROM public.lease_contract_item i JOIN public.lease_contract c USING(contract_id)
        WHERE c.contract_no=%s AND i.line_no=1''', (prefix+'004',), 'lease_item_draft_only')
    check('cannot repurpose a contracted project', '''UPDATE public.storage_project p
        SET operator_org_id=(SELECT o.organization_id FROM public.organization o WHERE o.organization_id<>p.operator_org_id
                             ORDER BY o.organization_id LIMIT 1)
        WHERE p.project_id=(SELECT project_id FROM public.lease_contract WHERE contract_no=%s)''',
        (prefix+'004',), 'lease_project_formal_terms')

    move = ITEM.format("contract_id=(SELECT contract_id FROM public.lease_contract WHERE contract_no=%s),line_no=999")
    check('cannot move a draft line into a formal contract', move,
          (prefix+'004', 1, prefix+'006'), 'lease_item_draft_only')
    check('cannot move a formal line back to a draft', move,
          (prefix+'006', 1, prefix+'004'), 'lease_item_terms_frozen')
    check('formal line accepts unchanged planned fields', ITEM.format('planned_end_at=planned_end_at'),
          (1, prefix+'004'))
    check('formal header accepts unchanged terms', CONTRACT.format('confirmed_at=confirmed_at'), (prefix+'004',))
    project = " WHERE project_id=(SELECT project_id FROM public.lease_contract WHERE contract_no=%s)"
    check('cannot change purpose of contracted project', 'UPDATE public.storage_project SET purpose_id=3' + project,
          (prefix+'004',), 'lease_project_formal_terms')
    check('contracted project accepts unchanged purpose', 'UPDATE public.storage_project SET purpose_id=purpose_id' + project,
          (prefix+'004',))

    check('cannot backdate a new formal cancellation before confirmation',
          ITEM.format("cancelled_at=recorded_at,cancel_reason='withdrawn'"),
          (2, prefix+'007'), 'lease_item_cancellation_after_confirmation')
    check('formal line may be cancelled exactly at confirmation',
          ITEM.format("cancelled_at='2026-11-21 10:00+08',cancel_reason='withdrawn'"), (2, prefix+'007'))

    def cancelled_in_draft(db):
        check_one(db.execute("""INSERT INTO public.lease_contract_item
            (lease_contract_item_id,contract_id,pack_id,line_no,planned_start_at,planned_end_at,data_origin,recorded_at,source_ref)
            SELECT 'preconfirm-cancelled-line',i.contract_id,i.pack_id,2,i.planned_start_at,i.planned_end_at,'synthetic',i.recorded_at,'test'
            FROM public.lease_contract_item i JOIN public.lease_contract c USING(contract_id)
            WHERE c.contract_no=%s AND line_no=1""", (prefix+'006',)))
        check_one(db.execute(ITEM.format("cancelled_at='2026-11-20 13:00+08',cancel_reason='withdrawn'"), (2, prefix+'006')))
        check_one(db.execute(CONTRACT.format("status='confirmed',confirmed_at='2026-11-21 10:00+08'"), (prefix+'006',)))

    run_case(c, 'pre-confirmation draft cancellation survives confirmation of the remaining line', cancelled_in_draft)


def race_edit_first(c, conninfo, commit_edit):
    draft_no = 'SIM-LC5-20261122-006'
    query = """SELECT i.planned_end_at FROM public.lease_contract_item i JOIN public.lease_contract c USING(contract_id)
               WHERE c.contract_no=%s AND i.line_no=1"""
    initial_end, = c.execute(query, (draft_no,)).fetchone()

    def confirm(second):
        with second.transaction(force_rollback=True):
            second.execute('SET TRANSACTION ISOLATION LEVEL READ COMMITTED')
            check_one(second.execute(CONTRACT.format("status='confirmed',confirmed_at='2026-11-21 17:00+08'"), (draft_no,)))
            second.execute('SET CONSTRAINTS ALL IMMEDIATE')
            expected_end = initial_end + timedelta(minutes=15) if commit_edit else initial_end
            if second.execute(query, (draft_no,)).fetchone() != (expected_end,):
                raise AssertionError('Confirmation did not see the final planned interval')

    with connect_for_test(conninfo) as second, ThreadPoolExecutor(max_workers=1) as worker:
        with c.transaction(force_rollback=not commit_edit):
            c.execute('SET TRANSACTION ISOLATION LEVEL READ COMMITTED')
            check_one(c.execute(ITEM.format("planned_end_at=planned_end_at+interval '15 minutes'"), (1, draft_no)))
            c.execute('SET CONSTRAINTS ALL IMMEDIATE')
            result = worker.submit(confirm, second)
            wait_for_blocker(c, second.info.backend_pid, result)
        result.result(timeout=15)
    print('PASS concurrent amendment then confirmation: B waited and saw ' + (
        'the committed new end time; B rolled back' if commit_edit else 'the original end time after A rolled back; B rolled back'))


def race(c, conninfo, commit_first):
    draft_no = 'SIM-LC5-20261122-006'

    def edit(second):
        try:
            with second.transaction(force_rollback=True):
                second.execute('SET TRANSACTION ISOLATION LEVEL READ COMMITTED')
                check_one(second.execute(ITEM.format("planned_end_at=planned_end_at+interval '1 hour'"), (1, draft_no)))
                second.execute('SET CONSTRAINTS ALL IMMEDIATE')
        except psycopg.Error as error:
            if not commit_first:
                raise
            check_error(error, '23514', 'lease_item_terms_frozen')
        else:
            if commit_first:
                raise AssertionError('A line amendment succeeded after confirmation committed')

    with connect_for_test(conninfo) as second, ThreadPoolExecutor(max_workers=1) as worker:
        with c.transaction(force_rollback=not commit_first):
            c.execute('SET TRANSACTION ISOLATION LEVEL READ COMMITTED')
            check_one(c.execute(CONTRACT.format("status='confirmed',confirmed_at='2026-11-21 17:00+08'"), (draft_no,)))
            c.execute('SET CONSTRAINTS ALL IMMEDIATE')
            result = worker.submit(edit, second)
            wait_for_blocker(c, second.info.backend_pid, result)
        result.result(timeout=15)
    print('PASS concurrent confirmation and line amendment: B waited; ' + (
        'A committed, B rejected [23514 lease_item_terms_frozen]' if commit_first else
        'A rolled back, B amended the draft and rolled back'))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    destination = parser.add_mutually_exclusive_group(required=True)
    destination.add_argument('-d', '--database')
    destination.add_argument('--database-url')
    parser.add_argument('--commit-race', action='store_true', help='confirm a fixture in a one-use clone')
    args = parser.parse_args()
    conninfo = args.database_url or make_conninfo(dbname=args.database)
    with connect_for_test(conninfo) as connection:
        verify_terms(connection)
        race_edit_first(connection, conninfo, args.commit_race)
        race(connection, conninfo, args.commit_race)
