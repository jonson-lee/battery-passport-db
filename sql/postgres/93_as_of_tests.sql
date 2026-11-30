\set ON_ERROR_STOP on

-- Run against the integrated snapshot; all temporary facts roll back.
BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL lock_timeout = '5s';

CREATE FUNCTION pg_temp.check_history(label text, passed boolean) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    IF passed IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL %', label; END IF;
    RAISE NOTICE 'PASS %', label;
END;
$$;

DO $$
DECLARE
    item_id text;
    new_event_id CONSTANT text := 'as-of-demo-future-return';
    history record;
BEGIN
    SELECT i.lease_contract_item_id INTO STRICT item_id
    FROM public.lease_contract c JOIN public.lease_contract_item i USING (contract_id)
    WHERE c.contract_no = 'SIM-LC5-20261122-001' AND i.line_no = 1;

    FOR history IN SELECT * FROM (VALUES
        ('2026-11-20 11:50:00+08'::timestamptz, NULL, NULL::timestamptz),
        ('2026-11-20 11:51:00+08', 'draft', NULL),
        ('2026-11-20 13:00:00+08', 'reserved', NULL),
        ('2026-11-20 13:01:00+08', 'on_lease', NULL),
        ('2026-11-21 09:04:59+08', 'on_lease', NULL),
        ('2026-11-21 09:05:00+08', 'returned', '2026-11-21 08:55:00+08'),
        ('2026-11-21 09:09:59+08', 'returned', '2026-11-21 08:55:00+08'),
        ('2026-11-21 09:10:00+08', 'returned', '2026-11-21 09:00:00+08')
    ) AS examples(cutoff, expected_status, expected_return) LOOP
        PERFORM pg_temp.check_history('visibility/status/return at ' || history.cutoff,
            CASE WHEN history.expected_status IS NULL THEN NOT EXISTS (
                SELECT FROM public.lease_item_state_as_of(history.cutoff) s WHERE s.lease_contract_item_id = item_id
            ) ELSE (SELECT s.item_status = history.expected_status AND s.actual_return_at IS NOT DISTINCT FROM history.expected_return
                FROM public.lease_item_state_as_of(history.cutoff) s WHERE s.lease_contract_item_id = item_id) END);
    END LOOP;

    PERFORM pg_temp.check_history('future cancellation preserves a known reservation', (
        SELECT s.item_status = 'reserved' AND s.cancelled_at IS NULL AND s.cancel_reason IS NULL
        FROM public.lease_item_state_as_of('2026-11-21 20:59:59+08') s
        JOIN public.lease_contract c USING (contract_id) WHERE c.contract_no = 'SIM-LC5-20261122-003' AND s.line_no = 2));
    PERFORM pg_temp.check_history('item cancellation takes effect at its timestamp', (
        SELECT s.item_status = 'cancelled' AND s.cancel_reason IS NOT NULL
        FROM public.lease_item_state_as_of('2026-11-21 21:00:00+08') s
        JOIN public.lease_contract c USING (contract_id) WHERE c.contract_no = 'SIM-LC5-20261122-003' AND s.line_no = 2));
    PERFORM pg_temp.check_history('contract cancellation does not leak backwards', (
        SELECT status = 'confirmed' AND cancelled_at IS NULL AND cancel_reason IS NULL
        FROM public.lease_contracts_as_of('2026-11-20 16:59:59+08') WHERE contract_no = 'SIM-LC5-20261122-005'));
    PERFORM pg_temp.check_history('contract closure does not leak backwards', (
        SELECT status = 'confirmed' AND closed_at IS NULL
        FROM public.lease_contracts_as_of('2026-11-21 18:09:59+08') WHERE contract_no = 'SIM-LC5-20261122-001'));

    SELECT i.lease_contract_item_id INTO STRICT item_id
    FROM public.lease_contract c JOIN public.lease_contract_item i USING (contract_id)
    WHERE c.contract_no = 'SIM-LC5-20261122-002' AND i.line_no = 1;
    INSERT INTO public.lifecycle_event (event_id, battery_pack_id, actor_org_id, lease_contract_item_id,
        event_type, occurred_at, recorded_at, evidence_ref, data_origin)
    SELECT new_event_id, e.battery_pack_id, e.actor_org_id, item_id, 'lease_return',
        '2026-11-23 19:00+08', '2026-11-23 19:10+08', 'synthetic://part5/event/' || new_event_id, 'synthetic'
    FROM public.lifecycle_event e WHERE e.lease_contract_item_id = item_id AND e.event_type = 'lease_out';
    INSERT INTO public.lease_event_detail (event_id, recorded_by, notes)
    VALUES (new_event_id, 'SIM-CLERK-05-01', 'Received after the planned end; posted ten minutes later.');
    SET CONSTRAINTS ALL IMMEDIATE;
    PERFORM pg_temp.check_history('later return preserves the fixed snapshot and rental gate', (
        SELECT s.item_status = 'on_lease' AND g.rental_gate = 'actual_occupied'
        FROM public.v_part5_item_state s JOIN public.v_part5_pack_rental_gate g USING (pack_id)
        WHERE s.lease_contract_item_id = item_id));
    PERFORM pg_temp.check_history('later return stays invisible before entry', (
        SELECT s.item_status = 'on_lease' AND s.overdue = 1 FROM public.lease_item_state_as_of('2026-11-23 19:09:59+08') s
        WHERE s.lease_contract_item_id = item_id));
    PERFORM pg_temp.check_history('later return appears exactly at entry', (
        SELECT s.item_status = 'returned' AND s.actual_return_at = '2026-11-23 19:00+08'::timestamptz
            AND s.effective_return_event_id = new_event_id FROM public.lease_item_state_as_of('2026-11-23 19:10+08') s
        WHERE s.lease_contract_item_id = item_id));
END;
$$;
ROLLBACK;
