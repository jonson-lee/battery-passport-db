#!/usr/bin/env bash
set -euo pipefail

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo_root=$(dirname -- "$script_dir")
rebuild_python=${PG_REBUILD_PYTHON:-python3}

if (( $# != 0 )); then
    printf '%s\n' 'Usage: set DATABASE_URL or PGDATABASE, then run pg_rebuild.sh without arguments.' >&2
    exit 2
fi
if ! command -v psql >/dev/null; then
    printf '%s\n' 'PostgreSQL psql is required on PATH.' >&2
    exit 1
fi
if ! command -v "$rebuild_python" >/dev/null; then
    printf 'Python executable not found: %s\n' "$rebuild_python" >&2
    exit 1
fi
if [[ ! -r "$repo_root/data/final/IBA6151_Integrated.sqlite" ]]; then
    printf '%s\n' 'The integrated SQLite snapshot is missing or unreadable.' >&2
    exit 1
fi

target_conninfo=$("$rebuild_python" - <<'PY'
import os

try:
    from psycopg import ProgrammingError
    from psycopg.conninfo import conninfo_to_dict, make_conninfo
except ImportError as error:
    raise SystemExit(f"Install psycopg for the selected Python interpreter: {error}")

try:
    target = conninfo_to_dict(os.environ.get("DATABASE_URL") or "")
except ProgrammingError:
    raise SystemExit("DATABASE_URL must be a valid PostgreSQL connection string.")

if not target.get("dbname"):
    database = os.environ.get("PGDATABASE")
    if not database:
        raise SystemExit("Set a database name in DATABASE_URL or set PGDATABASE.")
    target["dbname"] = database

print(make_conninfo(**target))
PY
)

printf '%s\n' '1/3 Build tables, constraints, views, and indexes in the empty target database.'
psql -X --dbname="$target_conninfo" --set=ON_ERROR_STOP=1 --single-transaction \
    --file=- --file="$repo_root/sql/postgres/00_schema.sql" <<'SQL'
DO $$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM pg_catalog.pg_namespace
        WHERE nspname NOT IN ('public', 'information_schema') AND nspname !~ '^pg_'
    ) OR EXISTS (
        SELECT 1
        FROM pg_catalog.pg_depend AS dependency
        JOIN pg_catalog.pg_namespace AS namespace ON namespace.oid = dependency.refobjid
        WHERE dependency.refclassid = 'pg_catalog.pg_namespace'::regclass
            AND namespace.nspname = 'public'
    ) THEN
        RAISE EXCEPTION 'Target database is not empty. Use a newly created database.';
    END IF;
END;
$$;
SQL

printf '%s\n' '2/3 Import the integrated SQLite snapshot.'
"$rebuild_python" "$script_dir/pg_import.py" --database-url="$target_conninfo"
psql -X --dbname="$target_conninfo" --set=ON_ERROR_STOP=1 --command='ANALYZE'

printf '%s\n' '3/3 Verify the snapshot, views, demo queries, and write constraints.'
"$rebuild_python" "$script_dir/pg_validate.py" --database-url="$target_conninfo"
"$rebuild_python" "$script_dir/pg_verify_views.py" --database-url="$target_conninfo"
"$rebuild_python" "$script_dir/pg_verify_queries.py" --database-url="$target_conninfo"
psql -X --dbname="$target_conninfo" --set=ON_ERROR_STOP=1 \
    --file="$repo_root/sql/postgres/90_negative_tests.sql" \
    --file="$repo_root/sql/postgres/91_pack_integrity_tests.sql" \
    --file="$repo_root/sql/postgres/93_as_of_tests.sql"
"$rebuild_python" "$script_dir/pg_verify_integrity.py" --database-url="$target_conninfo"
"$rebuild_python" "$script_dir/pg_test_lease_events.py" --database-url="$target_conninfo"
"$rebuild_python" "$script_dir/pg_test_evidence_race.py" --database-url="$target_conninfo"
"$rebuild_python" "$script_dir/pg_test_contract_terms.py" --database-url="$target_conninfo"
"$rebuild_python" "$script_dir/pg_test_occupied_pack.py" --database-url="$target_conninfo"

printf '%s\n' 'PostgreSQL rebuild and acceptance checks passed.'
