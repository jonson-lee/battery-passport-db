\set ON_ERROR_STOP on

-- Run with psql after importing the integrated snapshot. No fixture writes are retained.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '15s';

CREATE FUNCTION pg_temp.assert_rejected(
    case_name text,
    statement text,
    expected_state text,
    expected_constraint text
) RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    actual_state text;
    actual_constraint text;
    actual_message text;
    affected_rows bigint;
BEGIN
    BEGIN
        EXECUTE statement;
        GET DIAGNOSTICS affected_rows = ROW_COUNT;
        IF affected_rows <> 1 THEN
            RAISE EXCEPTION 'Expected to affect one fixture row, got %', affected_rows;
        END IF;
        SET CONSTRAINTS ALL IMMEDIATE;
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS actual_state = RETURNED_SQLSTATE,
            actual_constraint = CONSTRAINT_NAME, actual_message = MESSAGE_TEXT;
        IF actual_state IS DISTINCT FROM expected_state
            OR actual_constraint IS DISTINCT FROM expected_constraint THEN
            RAISE EXCEPTION '%: expected % %, got % % (%)',
                case_name, expected_state, expected_constraint, actual_state, actual_constraint, actual_message;
        END IF;
        RAISE NOTICE 'PASS % [% %]', case_name, actual_state, actual_constraint;
        RETURN;
    END;
    RAISE EXCEPTION '%: accepted, expected % %', case_name, expected_state, expected_constraint;
END;
$$;

DO $$
DECLARE
    active_member record;
    spare_cell record;
    test_installation CONSTANT text := $sql$
        INSERT INTO public.battery_pack_unit (
            pack_unit_id, pack_id, unit_id, occurrence_no, assessment_id,
            position_code, joined_at, join_reason, added_by_job_code,
            data_origin, recorded_at, source_ref
        ) VALUES (
            -9100001, %L, %L, 1, %L, %L, %L, 'initial_assembly', %L,
            'synthetic', %L, 'sql-negative-test'
        )
    $sql$;
BEGIN
    -- Use a valid existing job on an unleased pack to isolate membership constraints.
    SELECT member.pack_id, member.position_code, member.joined_at, member.added_by_job_code,
           member.recorded_at
    INTO STRICT active_member
    FROM public.battery_pack_unit AS member
    WHERE member.removed_at IS NULL
        AND member.added_by_job_code IS NOT NULL
        AND NOT EXISTS (
            SELECT 1 FROM public.lease_contract_item AS item WHERE item.pack_id = member.pack_id
        )
    ORDER BY member.pack_unit_id
    LIMIT 1;

    SELECT assessment.assessment_id, assessment.unit_id
    INTO STRICT spare_cell
    FROM public.eligibility_assessment AS assessment
    WHERE assessment.status = 'final' AND assessment.final_purpose_id BETWEEN 1 AND 9
        AND NOT EXISTS (
            SELECT 1 FROM public.battery_pack_unit AS member WHERE member.unit_id = assessment.unit_id
        )
    ORDER BY assessment.assessment_id
    LIMIT 1;

    PERFORM pg_temp.assert_rejected(
        'same position with overlapping installations',
        format(test_installation, active_member.pack_id, spare_cell.unit_id, spare_cell.assessment_id,
            active_member.position_code, active_member.joined_at, active_member.added_by_job_code,
            active_member.recorded_at),
        '23P01', 'battery_pack_unit_no_position_overlap'
    );
    PERFORM pg_temp.assert_rejected(
        'installation references a missing cell',
        format(test_installation, active_member.pack_id, 'sql-negative-test/missing-cell',
            spare_cell.assessment_id, 'SQL-NEGATIVE-TEST', active_member.joined_at,
            active_member.added_by_job_code, active_member.recorded_at),
        '23503', 'battery_pack_unit_unit_id_fkey'
    );
    PERFORM pg_temp.assert_rejected(
        'installation has no assessment',
        format(test_installation, active_member.pack_id, spare_cell.unit_id, NULL, 'SQL-NEGATIVE-TEST',
            active_member.joined_at, active_member.added_by_job_code, active_member.recorded_at),
        '23514', 'battery_pack_unit_synthetic_assessment_check'
    );
    PERFORM pg_temp.assert_rejected(
        'release cites an inspection from a different pack',
        $sql$
            INSERT INTO public.service_release_inspection (release_code, inspection_code)
            SELECT release.release_code, inspection.inspection_code
            FROM public.service_release AS release
            JOIN public.pack_inspection AS inspection ON inspection.pack_id <> release.pack_id
            ORDER BY release.release_code, inspection.inspection_code
            LIMIT 1
        $sql$,
        '23503', 'service_release_inspection_inspection_fkey'
    );
    PERFORM pg_temp.assert_rejected(
        'duplicate organization primary key',
        $sql$
            INSERT INTO public.organization (organization_id, name, data_origin)
            SELECT organization_id, name, data_origin
            FROM public.organization
            ORDER BY organization_id
            LIMIT 1
        $sql$,
        '23505', 'organization_pkey'
    );
    PERFORM pg_temp.assert_rejected(
        'assessment selects a non-best candidate',
        'UPDATE public.eligibility_assessment SET group_no = 1 WHERE assessment_id = 605',
        '23503', 'eligibility_assessment_best_match_fk'
    );
    PERFORM pg_temp.assert_rejected(
        'remove the selected flag while an assessment references the candidate',
        $sql$UPDATE public.matchresult SET is_best = false
             WHERE test_id = 'SIM-TEST-000605' AND group_no = 2$sql$,
        '23503', 'eligibility_assessment_best_match_fk'
    );
    PERFORM pg_temp.assert_rejected(
        'two best candidates for one test',
        $sql$UPDATE public.matchresult SET is_best = true
             WHERE test_id = 'SIM-TEST-000605' AND group_no = 1$sql$,
        '23505', 'matchresult_one_best_per_test'
    );
    PERFORM pg_temp.assert_rejected(
        'cancellation reason without cancellation time',
        $sql$UPDATE public.lease_contract_item i SET cancel_reason = 'customer request'
             FROM public.lease_contract c WHERE i.contract_id = c.contract_id
               AND c.contract_no = 'SIM-LC5-20261122-007' AND i.line_no = 2$sql$,
        '23514', 'lease_contract_item_cancellation_check'
    );
    PERFORM pg_temp.assert_rejected(
        'cancellation time without a reason',
        $sql$UPDATE public.lease_contract_item i SET cancelled_at = c.confirmed_at
             FROM public.lease_contract c WHERE i.contract_id = c.contract_id
               AND c.contract_no = 'SIM-LC5-20261122-007' AND i.line_no = 2$sql$,
        '23514', 'lease_contract_item_cancellation_check'
    );
END;
$$;

-- A transaction can correct a selection and every referring assessment together.
SET CONSTRAINTS eligibility_assessment_best_match_fk DEFERRED;
UPDATE public.matchresult SET is_best = false WHERE test_id = 'SIM-TEST-000605' AND group_no = 2;
UPDATE public.matchresult SET is_best = true WHERE test_id = 'SIM-TEST-000605' AND group_no = 1;
UPDATE public.eligibility_assessment SET group_no = 1 WHERE test_id = 'SIM-TEST-000605';
SET CONSTRAINTS eligibility_assessment_best_match_fk IMMEDIATE;

UPDATE public.lease_contract_item i SET cancel_reason = 'customer request', cancelled_at = c.confirmed_at
FROM public.lease_contract c WHERE i.contract_id = c.contract_id
    AND c.contract_no = 'SIM-LC5-20261122-007' AND i.line_no = 2;
SET CONSTRAINTS ALL IMMEDIATE;

ROLLBACK;
