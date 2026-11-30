\set ON_ERROR_STOP on
-- Run after importing the standard snapshot. Packs 0001, 0017 and 0018 are unleased fixtures.
BEGIN;
SET LOCAL lock_timeout = '5s';

CREATE PROCEDURE pg_temp.expect_pack_error(test_sql text, errcode text, rule_name text)
LANGUAGE plpgsql AS $$
DECLARE
    actual_rule text;
    affected integer;
BEGIN
    BEGIN
        EXECUTE test_sql;
        GET DIAGNOSTICS affected = ROW_COUNT;
        IF affected <> 1 THEN
            RAISE EXCEPTION 'Expected one affected row, got % for %', affected, test_sql;
        END IF;
        SET CONSTRAINTS ALL IMMEDIATE;
    EXCEPTION WHEN integrity_constraint_violation THEN
        GET STACKED DIAGNOSTICS actual_rule = CONSTRAINT_NAME;
        IF SQLSTATE <> errcode OR actual_rule IS DISTINCT FROM rule_name THEN
            RAISE;
        END IF;
        RAISE NOTICE 'PASS expected rejection [% %]', errcode, rule_name;
        RETURN;
    END;
    RAISE EXCEPTION 'Expected % for %', rule_name, test_sql;
END;
$$;

-- 00001 uses exactly inspection 00001. Both source orders are NULL.
CALL pg_temp.expect_pack_error($q$UPDATE service_release SET composition_order = 1 WHERE release_code = 'SIM-REL-00001'$q$, '23514', 'release_evidence_composition_order');
CALL pg_temp.expect_pack_error($q$UPDATE pack_inspection SET composition_order = 1 WHERE inspection_code = 'SIM-INSP-00001'$q$, '23514', 'release_evidence_composition_order');
CALL pg_temp.expect_pack_error($q$UPDATE service_release SET decided_at = composition_as_of WHERE release_code = 'SIM-REL-00001'$q$, '23514', 'release_evidence_inspection_time');
CALL pg_temp.expect_pack_error($q$UPDATE pack_inspection SET inspected_at = inspected_at + interval '1 day' WHERE inspection_code = 'SIM-INSP-00001'$q$, '23514', 'release_evidence_inspection_time');
CALL pg_temp.expect_pack_error($q$DELETE FROM service_release_inspection WHERE release_code = 'SIM-REL-00001'$q$, '23514', 'allowed_release_requires_passing_inspection');
CALL pg_temp.expect_pack_error($q$UPDATE pack_inspection SET inspection_result = 'fail' WHERE inspection_code = 'SIM-INSP-00001'$q$, '23514', 'allowed_release_requires_passing_inspection');
CALL pg_temp.expect_pack_error($q$UPDATE service_release SET decision_result = 'allowed' WHERE release_code = 'SIM-REL-00095'$q$, '23514', 'allowed_release_requires_passing_inspection');

-- 0161 and 0162 record maintenance for two different packs, 0017 and 0018.
CALL pg_temp.expect_pack_error($q$INSERT INTO maintenance_event (maintenance_id, maintenance_type, problem_summary, action_summary)
    SELECT event_id, 'fault_diagnosis', 'test', 'test' FROM lifecycle_event WHERE battery_unit_id IS NOT NULL LIMIT 1$q$, '23503', 'maintenance_event_typed_parent_fk');
CALL pg_temp.expect_pack_error($q$UPDATE lifecycle_event SET actor_org_id = NULL WHERE event_id = (SELECT maintenance_id FROM assembly_job WHERE job_code = 'SIM-JOB-0161')$q$, '23503', 'maintenance_event_typed_parent_fk');
CALL pg_temp.expect_pack_error($q$UPDATE lifecycle_event SET event_type = 'inspection' WHERE event_id = (SELECT maintenance_id FROM assembly_job WHERE job_code = 'SIM-JOB-0161')$q$, '23503', 'maintenance_event_typed_parent_fk');
CALL pg_temp.expect_pack_error($q$UPDATE assembly_job SET maintenance_id = (SELECT maintenance_id FROM assembly_job WHERE job_code = 'SIM-JOB-0162') WHERE job_code = 'SIM-JOB-0161'$q$, '23503', 'assembly_job_maintenance_pack_fk');
CALL pg_temp.expect_pack_error($q$UPDATE pack_inspection SET triggered_by_job_code = 'SIM-JOB-0161', triggered_by_maintenance_id = NULL WHERE inspection_code = 'SIM-INSP-00001'$q$, '23503', 'pack_inspection_job_pack_fk');
CALL pg_temp.expect_pack_error($q$UPDATE pack_inspection SET triggered_by_job_code = NULL, triggered_by_maintenance_id = (SELECT maintenance_id FROM assembly_job WHERE job_code = 'SIM-JOB-0161') WHERE inspection_code = 'SIM-INSP-00001'$q$, '23503', 'pack_inspection_maintenance_pack_fk');

CALL pg_temp.expect_pack_error('UPDATE battery_pack_unit SET added_by_job_code = NULL WHERE pack_unit_id = 1', '23514', 'pack_unit_add_source_check');
CALL pg_temp.expect_pack_error('UPDATE battery_pack_unit SET removed_by_job_code = NULL WHERE pack_unit_id = 66', '23514', 'pack_unit_remove_source_check');
CALL pg_temp.expect_pack_error($q$UPDATE battery_pack_unit SET added_by_maintenance_id = (SELECT maintenance_id FROM assembly_job WHERE job_code = 'SIM-JOB-0161'), source_missing_reason = 'unavailable' WHERE pack_unit_id = 66$q$, '23514', 'pack_unit_add_source_check');
CALL pg_temp.expect_pack_error($q$UPDATE battery_pack_unit SET added_by_job_code = 'SIM-JOB-0162' WHERE pack_unit_id = 66$q$, '23503', 'pack_unit_add_job_pack_fk');
CALL pg_temp.expect_pack_error($q$UPDATE battery_pack_unit SET removed_by_job_code = 'SIM-JOB-0162' WHERE pack_unit_id = 66$q$, '23503', 'pack_unit_remove_job_pack_fk');
CALL pg_temp.expect_pack_error($q$UPDATE battery_pack_unit SET added_by_job_code = NULL, added_by_maintenance_id = (SELECT maintenance_id FROM assembly_job WHERE job_code = 'SIM-JOB-0162') WHERE pack_unit_id = 66$q$, '23503', 'pack_unit_add_maintenance_pack_fk');
CALL pg_temp.expect_pack_error($q$UPDATE battery_pack_unit SET removed_by_job_code = NULL, removed_by_maintenance_id = (SELECT maintenance_id FROM assembly_job WHERE job_code = 'SIM-JOB-0162') WHERE pack_unit_id = 66$q$, '23503', 'pack_unit_remove_maintenance_pack_fk');

-- Change both ends of an ordered composition and preserve a cited inspection
-- with observations. A missing source document is admissible with a reason.
UPDATE pack_inspection SET composition_order = 1, inspection_result = 'pass_with_observation'
WHERE inspection_code = 'SIM-INSP-00001';
UPDATE service_release SET composition_order = 1 WHERE release_code = 'SIM-REL-00001';
UPDATE battery_pack_unit SET added_by_job_code = NULL, source_missing_reason = 'Original job record unavailable'
WHERE pack_unit_id = 1;
UPDATE battery_pack_unit SET removed_by_job_code = NULL,
    removed_by_maintenance_id = (SELECT maintenance_id FROM assembly_job WHERE job_code = 'SIM-JOB-0161')
WHERE pack_unit_id = 66;
SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;
