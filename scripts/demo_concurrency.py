#!/usr/bin/env python3
"""Demonstrate overlapping confirmations in two PostgreSQL sessions."""

import argparse
import sys

import psycopg
from psycopg.conninfo import make_conninfo

from pg_verify_integrity import check_concurrent_leases, connect_for_test


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    destination = parser.add_mutually_exclusive_group(required=True)
    destination.add_argument("-d", "--database", help="Disposable PostgreSQL database name")
    destination.add_argument("--database-url", help="Disposable PostgreSQL libpq connection string")
    parser.add_argument('--commit-race', action='store_true',
                        help='preserve the winning formal contract in a disposable database clone')
    args = parser.parse_args()
    if not (args.database or args.database_url):
        parser.error("provide a non-empty test database name or connection string")

    try:
        conninfo = args.database_url or make_conninfo(dbname=args.database)
        with connect_for_test(conninfo) as first:
            print(f"Testing two READ COMMITTED transactions in {first.info.dbname}.")
            check_concurrent_leases(first, conninfo, explain=True, commit_first=args.commit_race)
    except (AssertionError, psycopg.Error, TimeoutError) as error:
        print(f"FAIL concurrency demonstration: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
