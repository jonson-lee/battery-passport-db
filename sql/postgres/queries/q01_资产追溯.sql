-- 单元身份、来源、诊断、资格、组包及实际租赁。修改 parameters 可追溯其他单元。
-- 串号只在标识命名空间内唯一；来源先聚合，避免与安装或租赁明细相乘。
WITH parameters AS (
    SELECT 'section1-sim-v1:battery-serial'::text AS identifier_namespace,
           'SIM-SN-000681'::text AS unit_serial
)
SELECT unit.external_identifier AS unit_serial,
       unit.unit_id,
       unit.data_origin AS unit_data_origin,
       coalesce(provenance.source_records, '[]'::jsonb) AS source_records,
       reference.reference_battery_id,
       test.test_id,
       matched.group_no AS match_group,
       matched.charge_curve_id,
       matched.discharge_curve_id,
       matched.joint_rmse_v,
       assessment.assessment_id,
       assessment.status AS assessment_status,
       purpose.purpose_code,
       assessment.final_score,
       pack.pack_code,
       installation.position_code,
       installation.joined_at,
       installation.removed_at,
       contract.contract_no,
       project.project_name,
       lease.item_status,
       lease.actual_handover_at,
       handover.release_code AS handover_release_code,
       lease.actual_return_at,
       previous_return.occurred_at AS superseded_return_at
FROM parameters
JOIN public.battery_unit AS unit
    ON unit.identifier_namespace = parameters.identifier_namespace
    AND unit.external_identifier = parameters.unit_serial
LEFT JOIN LATERAL (
    SELECT jsonb_agg(
        jsonb_build_object(
            'source_name', source.source_name,
            'source_file', link.source_file,
            'verification_status', link.source_verification_status,
            'evidence_ref', link.evidence_ref
        ) ORDER BY link.unit_source_id
    ) AS source_records
    FROM public.battery_unit_source AS link
    JOIN public.data_source AS source ON source.source_id = link.source_id
    WHERE link.unit_id = unit.unit_id
) AS provenance ON true
LEFT JOIN public.battery_unit_curve_reference AS reference ON reference.unit_id = unit.unit_id
LEFT JOIN public.diagnostictest AS test ON test.unit_id = unit.unit_id
LEFT JOIN public.eligibility_assessment AS assessment
    ON assessment.test_id = test.test_id AND assessment.unit_id = unit.unit_id
LEFT JOIN public.matchresult AS matched
    ON matched.test_id = test.test_id
    AND (matched.group_no = assessment.group_no OR (assessment.assessment_id IS NULL AND matched.is_best))
LEFT JOIN public.use_purpose AS purpose ON purpose.purpose_id = assessment.final_purpose_id
LEFT JOIN public.battery_pack_unit AS installation
    ON installation.unit_id = unit.unit_id AND installation.assessment_id = assessment.assessment_id
LEFT JOIN public.battery_pack AS pack ON pack.pack_id = installation.pack_id
-- 仅列出实际占用时间与该次安装相交的租赁。安装和占用均按左闭右开区间核对。
LEFT JOIN public.v_part5_item_state AS lease
    ON lease.pack_id = pack.pack_id
    AND lease.actual_handover_at IS NOT NULL
    AND (installation.removed_at IS NULL OR lease.actual_handover_at < installation.removed_at)
    AND (lease.actual_return_at IS NULL
         OR greatest(installation.joined_at, lease.actual_handover_at) < lease.actual_return_at)
LEFT JOIN public.lease_contract AS contract ON contract.contract_id = lease.contract_id
LEFT JOIN public.storage_project AS project ON project.project_id = lease.project_id
LEFT JOIN public.v_part5_effective_lease_events AS handover ON handover.event_id = lease.effective_out_event_id
LEFT JOIN public.v_part5_effective_lease_events AS returned ON returned.event_id = lease.effective_return_event_id
LEFT JOIN public.lifecycle_event AS previous_return ON previous_return.event_id = returned.supersedes_event_id
ORDER BY test.test_id, assessment.assessment_id, matched.group_no, installation.joined_at,
         installation.pack_unit_id, lease.actual_handover_at, lease.lease_contract_item_id;
