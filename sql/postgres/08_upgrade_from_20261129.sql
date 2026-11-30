\set ON_ERROR_STOP on
-- Run as the owner of the original PostgreSQL 17 schema, first on a restored
-- copy of that database. The migration keeps business rows and the original
-- view names. A failed statement aborts the complete transaction in psql -f.
BEGIN;
SET LOCAL lock_timeout = '10s';

-- Stabilize existing facts, reference data and business decisions throughout
-- verification. Failing to acquire any lock leaves the database untouched.
LOCK TABLE public.matchresult, public.eligibility_assessment, public.lifecycle_event,
    public.maintenance_event, public.assembly_job, public.battery_pack, public.battery_pack_unit,
    public.pack_inspection, public.service_release, public.service_release_inspection,
    public.storage_project, public.lease_contract, public.lease_contract_item, public.lease_event_detail
    IN ACCESS EXCLUSIVE MODE;
DO $$
BEGIN
    IF to_regclass('public.v_part5_item_state') IS NULL OR NOT EXISTS (
        SELECT FROM pg_constraint WHERE conrelid = 'public.eligibility_assessment'::regclass
          AND conname = 'eligibility_assessment_test_id_group_no_fkey'
    ) OR to_regprocedure('public.lease_item_state_as_of(timestamptz)') IS NOT NULL THEN
        RAISE EXCEPTION 'Expected the previous 2026-11-29 PostgreSQL schema. This upgrade applies once.';
    END IF;
END;
$$;

\ir 04_assessment_integrity.sql
\ir 04_pack_integrity.sql
\ir 05_views.sql
\ir 04_lease_events.sql

-- ALTER TABLE already validated stored CHECKs and FKs. A newly installed
-- trigger runs only for future writes: explicitly validate the preexisting
-- release evidence, parent/detail pairing, dated handovers, correction chains
-- and actual occupancy. Do not reapply present ownership to a past handover.
DO $$
DECLARE
    fact_id text;
    decision_code text;
BEGIN
    FOR decision_code IN SELECT release_code FROM public.service_release ORDER BY release_code LOOP
        PERFORM public.validate_release_evidence(decision_code);
    END LOOP;
    FOR fact_id IN
        SELECT event_id FROM public.lifecycle_event WHERE event_type IN ('lease_out','lease_return')
        UNION SELECT event_id FROM public.lease_event_detail ORDER BY event_id
    LOOP
        PERFORM public.check_lease_event_pair(fact_id, true);
    END LOOP;
END;
$$;
SET CONSTRAINTS ALL IMMEDIATE;
COMMIT;
