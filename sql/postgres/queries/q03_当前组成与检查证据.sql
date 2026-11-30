-- 截至指定时点的成员、最新放行，以及放行所引用的检查。修改 parameters 可回看换件前后。
-- 回顾业务发生时间；组主表状态取存档值。此查询不重建当时工作人员已录入的信息。
WITH parameters AS (
    SELECT 'SIM-PACK-0020'::text AS pack_code,
           timestamptz '2026-11-22 12:00:00+08:00' AS snapshot_at
), selected_pack AS (
    SELECT pack.pack_id, pack.pack_code, pack.business_status, parameters.snapshot_at
    FROM parameters
    JOIN public.battery_pack AS pack ON pack.pack_code = parameters.pack_code
    WHERE coalesce(pack.formed_at, pack.recorded_at) <= parameters.snapshot_at
), latest_release AS (
    SELECT release.*
    FROM selected_pack AS pack
    JOIN public.service_release AS release
        ON release.pack_id = pack.pack_id AND release.decided_at <= pack.snapshot_at
    ORDER BY release.decided_at DESC, release.release_code COLLATE "C" DESC
    LIMIT 1
), member_states AS (
    SELECT member.pack_unit_id, member.unit_id, member.position_code, member.joined_at, member.assessment_id,
           public.pack_member_present(member.joined_at, member.removed_at, member.join_order, member.remove_order,
               pack.snapshot_at) AS current_member,
           public.pack_member_present(member.joined_at, member.removed_at, member.join_order, member.remove_order,
               release.composition_as_of, release.composition_order) AS member_at_release
    FROM selected_pack AS pack
    JOIN public.battery_pack_unit AS member ON member.pack_id = pack.pack_id
    LEFT JOIN latest_release AS release ON true
)
SELECT pack.pack_code,
       pack.snapshot_at,
       pack.business_status AS recorded_business_status,
       member.position_code,
       unit.external_identifier AS unit_serial,
       member.pack_unit_id,
       member.joined_at,
       member.assessment_id,
       release.release_code,
       release.decision_result,
       release.decided_at,
       release.composition_as_of,
       CASE WHEN release.release_code IS NOT NULL THEN
           NOT EXISTS (
               SELECT 1
               FROM member_states AS history
               WHERE history.current_member IS DISTINCT FROM history.member_at_release
           )
       END AS release_composition_matches_snapshot,
       coalesce(evidence.inspections, '[]'::jsonb) AS inspection_evidence
FROM selected_pack AS pack
LEFT JOIN latest_release AS release ON true
LEFT JOIN member_states AS member ON member.current_member
LEFT JOIN public.battery_unit AS unit ON unit.unit_id = member.unit_id
LEFT JOIN LATERAL (
    SELECT jsonb_agg(
        jsonb_build_object(
            'inspection_code', inspection.inspection_code,
            'result', inspection.inspection_result,
            'inspected_at', inspection.inspected_at,
            'report_ref', inspection.report_ref,
            'matches_release_composition', inspection.pack_id = release.pack_id
                AND inspection.composition_as_of = release.composition_as_of
                AND inspection.composition_order IS NOT DISTINCT FROM release.composition_order,
            'inspected_by_decision', inspection.inspected_at <= release.decided_at
        ) ORDER BY inspection.inspected_at, inspection.inspection_code
    ) AS inspections
    FROM public.service_release_inspection AS link
    JOIN public.pack_inspection AS inspection ON inspection.inspection_code = link.inspection_code
    WHERE link.release_code = release.release_code
) AS evidence ON true
ORDER BY member.position_code, member.pack_unit_id;
