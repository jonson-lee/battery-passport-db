#!/usr/bin/env python3
"""Check that two writers cannot jointly delete the last passing release evidence."""

import argparse
import sys
from concurrent.futures import ThreadPoolExecutor
from time import monotonic, sleep
from uuid import uuid4

import psycopg
from psycopg.conninfo import make_conninfo

from pg_verify_integrity import check_error, check_one, connect_for_test, fixture


DELETE_LINK = "DELETE FROM public.service_release_inspection WHERE release_code = %s AND inspection_code = %s"


def create_fixture(connection, tag):
    # The snapshot contains two passing inspections of this exact composition.
    # Allocate a fresh release number, including when two copies of this test run.
    with connection.transaction():
        connection.execute("SELECT pg_advisory_xact_lock(hashtextextended('iba6151/evidence-test-fixture', 0))")
        release, = fixture(connection, "available release code", """
            SELECT 'SIM-REL-' || lpad(n::text, 5, '0') AS code
            FROM generate_series(99999, 0, -1) AS slots(n)
            WHERE NOT EXISTS (SELECT 1 FROM public.service_release
                              WHERE release_code = 'SIM-REL-' || lpad(n::text, 5, '0'))
            LIMIT 1
            """)
        check_one(connection.execute("""
            INSERT INTO public.service_release (
                release_code, pack_id, responsible_org_id, purpose_id, purpose_basis_version,
                decided_at, composition_as_of, composition_order, decision_result, decision_reason,
                data_origin, recorded_at, source_ref
            )
            SELECT %s, pack_id, responsible_org_id, purpose_id, purpose_basis_version,
                decided_at, composition_as_of, composition_order, 'allowed', 'integrity verification',
                'synthetic', recorded_at, %s FROM public.service_release WHERE release_code = 'SIM-REL-00178'
            """, (release, tag)))
        for inspection in ('SIM-INSP-00174', 'SIM-INSP-00022'):
            check_one(connection.execute("""
                INSERT INTO public.service_release_inspection (release_code, inspection_code) VALUES (%s, %s)
                """, (release, inspection)))
    return release


def verify_race(first, conninfo, release):
    def second_delete(second):
        try:
            with second.transaction(force_rollback=True):
                second.execute('SET TRANSACTION ISOLATION LEVEL READ COMMITTED')
                check_one(second.execute(DELETE_LINK, (release, 'SIM-INSP-00022')))
                second.execute('SET CONSTRAINTS ALL IMMEDIATE')
        except psycopg.Error as error:
            check_error(error, '23514', 'allowed_release_requires_passing_inspection')
        else:
            raise AssertionError('Second writer could remove the last passing inspection')

    with connect_for_test(conninfo) as second, ThreadPoolExecutor(max_workers=1) as worker:
        with first.transaction():
            first.execute('SET TRANSACTION ISOLATION LEVEL READ COMMITTED')
            check_one(first.execute(DELETE_LINK, (release, 'SIM-INSP-00174')))
            first.execute('SET CONSTRAINTS ALL IMMEDIATE')
            result = worker.submit(second_delete, second)
            deadline = monotonic() + 5
            while monotonic() < deadline:
                blockers, = first.execute('SELECT pg_blocking_pids(%s)', (second.info.backend_pid,)).fetchone()
                if first.info.backend_pid in blockers:
                    break
                if result.done():
                    result.result()
                    raise AssertionError('Second writer finished before the first committed')
                sleep(0.025)
            else:
                raise AssertionError('Second writer did not wait on the release row')
        result.result(timeout=15)
    remaining = first.execute("SELECT inspection_code FROM public.service_release_inspection WHERE release_code = %s",
                              (release,)).fetchall()
    if remaining != [('SIM-INSP-00022',)]:
        raise AssertionError(f'Unexpected surviving evidence: {remaining}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    destination = parser.add_mutually_exclusive_group(required=True)
    destination.add_argument('-d', '--database', help='Disposable PostgreSQL database name')
    destination.add_argument('--database-url', help='Disposable PostgreSQL libpq connection string')
    args = parser.parse_args()
    conninfo = args.database_url or make_conninfo(dbname=args.database)
    tag = 'evidence-race/' + uuid4().hex
    try:
        with connect_for_test(conninfo) as first:
            release = create_fixture(first, tag)
            try:
                verify_race(first, conninfo, release)
            finally:
                with first.transaction():
                    first.execute("DELETE FROM public.service_release_inspection WHERE release_code = %s", (release,))
                    check_one(first.execute("DELETE FROM public.service_release WHERE release_code = %s AND source_ref = %s",
                                            (release, tag)))
        print('PASS concurrent deletions: B waited for A, rejected [23514 allowed_release_requires_passing_inspection]; one inspection survived, fixture removed.')
    except (AssertionError, psycopg.Error, TimeoutError) as error:
        print(f'FAIL: {error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
