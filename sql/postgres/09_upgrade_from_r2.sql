\set ON_ERROR_STOP on
-- Apply once to a restored revision-2 database as its schema owner.
BEGIN;
SET LOCAL lock_timeout = '10s';
LOCK TABLE public.battery_pack, public.battery_pack_unit, public.lease_contract,
    public.lease_contract_item, public.lease_event_detail, public.lifecycle_event,
    public.storage_project IN ACCESS EXCLUSIVE MODE;
DO $$
BEGIN
    IF to_regprocedure('public.check_lease_event_pair(text,boolean)') IS NULL
       OR to_regprocedure('public.lease_item_state_as_of(timestamptz)') IS NULL
       OR to_regprocedure('public.guard_contract_terms()') IS NOT NULL
       OR to_regprocedure('public.validate_occupied_pack(text)') IS NOT NULL THEN
        RAISE EXCEPTION 'Expected the revision-2 PostgreSQL schema. This upgrade applies once.';
    END IF;
END;
$$;

\ir 04_contract_terms.sql
\ir 04_occupied_pack.sql

-- Validate the facts that can be reconstructed from a pre-freeze database.
-- Install the guards and audit the existing rows in the same transaction.
DO $$
DECLARE
    target text;
    terminal record;
BEGIN
    FOR target IN SELECT pack_id FROM public.battery_pack ORDER BY pack_id LOOP
        PERFORM public.validate_occupied_pack(target);
    END LOOP;
    FOR terminal IN SELECT contract_id, closed_at FROM public.lease_contract WHERE status = 'closed' LOOP
        PERFORM public.check_contract_completion(terminal.contract_id, terminal.closed_at);
    END LOOP;
    SELECT i.lease_contract_item_id INTO target
    FROM public.lease_contract_item i JOIN public.lease_contract c USING (contract_id)
    JOIN public.lifecycle_event e USING (lease_contract_item_id)
    WHERE e.event_type = 'lease_out' AND (i.cancelled_at IS NOT NULL OR c.status = 'cancelled')
    LIMIT 1;
    IF FOUND THEN
        RAISE check_violation USING CONSTRAINT = 'lease_used_cancellation',
            MESSAGE = format('Existing cancelled contract or item has a handover on line %s', target);
    END IF;
END;
$$;
COMMIT;
