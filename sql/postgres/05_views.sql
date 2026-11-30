-- Views migrated from data/final/IBA6151_Integrated.sqlite.

-- Existing views reproduce the teaching snapshot. Pass a different instant to
-- lease_item_state_as_of() to investigate the lease ledger at that instant.
CREATE FUNCTION public.demo_snapshot_at() RETURNS timestamptz
LANGUAGE sql IMMUTABLE PARALLEL SAFE
RETURN timestamptz '2026-11-22 12:00:00+08:00';

-- A NULL sequence means the state after every operation at the given instant.
CREATE FUNCTION public.pack_member_present(
    joined_at timestamptz, removed_at timestamptz, join_order bigint, remove_order bigint,
    at_time timestamptz, at_order bigint DEFAULT NULL
) RETURNS boolean LANGUAGE sql IMMUTABLE PARALLEL SAFE
RETURN (joined_at < at_time OR (joined_at = at_time AND (at_order IS NULL OR coalesce(join_order, 0) <= at_order)))
   AND (removed_at IS NULL OR removed_at > at_time OR (removed_at = at_time AND (remove_order > at_order) IS TRUE));

-- Module 4: composition uses business-effective times. Master status fields
-- describe the stored pack record; the schema has no full status history.

CREATE OR REPLACE VIEW public.v_part4_assessment_pool AS
SELECT
    a.assessment_id,
    a.unit_id,
    a.status,
    a.final_purpose_id,
    up.purpose_code,
    a.final_score,
    a.assessment_time,
    u.registration_status,
    CASE WHEN a.status = 'final' AND a.final_purpose_id BETWEEN 1 AND 9
         THEN 1 ELSE 0 END AS is_assemblable
FROM public.eligibility_assessment AS a
JOIN public.battery_unit AS u ON u.unit_id = a.unit_id
LEFT JOIN public.use_purpose AS up ON up.purpose_id = a.final_purpose_id;

CREATE OR REPLACE VIEW public.v_part4_pack_current_composition AS
SELECT
    p.pack_id,
    p.pack_code,
    p.business_status,
    pu.pack_unit_id,
    pu.position_code,
    pu.unit_id,
    pu.assessment_id,
    a.status AS assessment_status,
    a.final_purpose_id,
    pu.joined_at
FROM public.battery_pack AS p
JOIN public.battery_pack_unit AS pu ON pu.pack_id = p.pack_id
JOIN public.eligibility_assessment AS a ON a.assessment_id = pu.assessment_id
WHERE p.recorded_at <= public.demo_snapshot_at() AND pu.recorded_at <= public.demo_snapshot_at()
    AND coalesce(p.formed_at, p.recorded_at) <= public.demo_snapshot_at()
    AND public.pack_member_present(pu.joined_at, pu.removed_at, pu.join_order, pu.remove_order, public.demo_snapshot_at());

CREATE OR REPLACE VIEW public.v_part4_pack_service_state AS
SELECT
    p.pack_id,
    p.pack_code,
    p.business_status,
    p.status_reason,
    latest.release_code AS latest_release_code,
    latest.purpose_id AS latest_purpose_id,
    latest.decision_result AS latest_decision_result,
    (
        SELECT COUNT(*)
        FROM public.battery_pack_unit AS pu
        WHERE pu.pack_id = p.pack_id AND pu.recorded_at <= public.demo_snapshot_at()
          AND public.pack_member_present(pu.joined_at, pu.removed_at, pu.join_order, pu.remove_order, public.demo_snapshot_at())
    ) AS current_member_count
FROM public.battery_pack AS p
LEFT JOIN LATERAL (
    SELECT r.release_code, r.purpose_id, r.decision_result
    FROM public.service_release AS r
    WHERE r.pack_id = p.pack_id AND r.decided_at <= public.demo_snapshot_at()
        AND r.recorded_at <= public.demo_snapshot_at()
    ORDER BY r.decided_at DESC, r.release_code COLLATE "C" DESC
    LIMIT 1
) AS latest ON TRUE
WHERE p.recorded_at <= public.demo_snapshot_at() AND (p.formed_at IS NULL OR p.formed_at <= public.demo_snapshot_at());

CREATE OR REPLACE VIEW public.v_part4_release_evidence AS
SELECT
    r.release_code,
    r.pack_id,
    r.purpose_id,
    r.decision_result,
    r.decided_at,
    r.composition_as_of,
    i.inspection_code,
    i.inspected_at,
    i.inspection_result,
    i.method_version
FROM public.service_release AS r
LEFT JOIN public.service_release_inspection AS ri ON ri.release_code = r.release_code
LEFT JOIN public.pack_inspection AS i ON i.inspection_code = ri.inspection_code;

CREATE OR REPLACE VIEW public.v_part4_allowed_release_without_evidence AS
SELECT r.release_code, r.pack_id, r.decided_at
FROM public.service_release AS r
WHERE r.decision_result = 'allowed'
  AND NOT EXISTS (
      SELECT 1
      FROM public.service_release_inspection AS ri
      JOIN public.pack_inspection AS i ON i.inspection_code = ri.inspection_code
      WHERE ri.release_code = r.release_code
        AND i.pack_id = r.pack_id
        AND i.composition_as_of = r.composition_as_of
        AND i.composition_order IS NOT DISTINCT FROM r.composition_order
        AND i.inspected_at <= r.decided_at
        AND i.inspection_result IN ('pass', 'pass_with_observation')
  );

CREATE OR REPLACE VIEW public.v_part4_deferred_release_without_reason AS
SELECT release_code, pack_id, decided_at
FROM public.service_release
WHERE decision_result = 'deferred'
  AND (missing_evidence_reason IS NULL OR btrim(missing_evidence_reason) = '');

CREATE OR REPLACE VIEW public.v_part4_inspection_empty_composition AS
SELECT i.inspection_code, i.pack_id, i.composition_as_of
FROM public.pack_inspection AS i
WHERE NOT EXISTS (
    SELECT 1
    FROM public.battery_pack_unit AS pu
    WHERE pu.pack_id = i.pack_id
      AND public.pack_member_present(pu.joined_at, pu.removed_at, pu.join_order, pu.remove_order,
            i.composition_as_of, i.composition_order)
);

CREATE OR REPLACE VIEW public.v_part4_pack_mixed_purpose AS
SELECT pu.pack_id, COUNT(DISTINCT a.final_purpose_id) AS purpose_count
FROM public.battery_pack_unit AS pu
JOIN public.eligibility_assessment AS a ON a.assessment_id = pu.assessment_id
GROUP BY pu.pack_id
HAVING COUNT(DISTINCT a.final_purpose_id) > 1;

-- Contract transitions have business timestamps. Plan edits, master-data edits
-- and cancellation recording delays have no independent version history.
CREATE FUNCTION public.lease_contracts_as_of(cutoff timestamptz)
RETURNS SETOF public.lease_contract LANGUAGE sql STABLE STRICT AS $$
    SELECT c.contract_id, c.contract_no, c.project_id, c.lessor_org_id, c.lessee_org_id,
        CASE WHEN c.cancelled_at <= cutoff THEN 'cancelled'
             WHEN c.closed_at <= cutoff THEN 'closed'
             WHEN c.confirmed_at <= cutoff THEN 'confirmed' ELSE 'draft' END,
        CASE WHEN c.confirmed_at <= cutoff THEN c.confirmed_at END,
        CASE WHEN c.closed_at <= cutoff THEN c.closed_at END,
        CASE WHEN c.cancelled_at <= cutoff THEN c.cancelled_at END,
        CASE WHEN c.cancelled_at <= cutoff THEN c.cancel_reason END,
        c.data_origin, c.recorded_at, c.source_ref
    FROM public.lease_contract c
    WHERE c.recorded_at <= cutoff
$$;

-- A correction supersedes its predecessor only once both its occurrence and
-- recording are visible. A later correction cannot erase an earlier snapshot.
CREATE FUNCTION public.effective_lease_events_as_of(cutoff timestamptz)
RETURNS SETOF public.lifecycle_event LANGUAGE sql STABLE STRICT AS $$
    WITH visible AS (
        SELECT e, d.supersedes_event_id
        FROM public.lifecycle_event e
        JOIN public.lease_event_detail d USING (event_id)
        WHERE e.event_type IN ('lease_out', 'lease_return')
            AND e.occurred_at <= cutoff AND e.recorded_at <= cutoff
    )
    SELECT (v.e).* FROM visible v
    WHERE NOT EXISTS (SELECT 1 FROM visible successor WHERE successor.supersedes_event_id = (v.e).event_id)
$$;

CREATE OR REPLACE VIEW public.v_part5_effective_lease_events AS
SELECT event.event_id, event.battery_unit_id, event.battery_pack_id, event.actor_org_id,
    event.from_owner_org_id, event.to_owner_org_id, event.lease_contract_item_id, event.event_type,
    event.occurred_at, event.recorded_at, event.evidence_ref, event.data_origin,
    detail.release_code, detail.recorded_by, detail.notes, detail.supersedes_event_id,
    item.contract_id, item.pack_id AS item_pack_id, contract.project_id, project.purpose_id,
    contract.status AS contract_status, contract.confirmed_at, contract.closed_at,
    contract.lessor_org_id, contract.lessee_org_id
FROM public.effective_lease_events_as_of(public.demo_snapshot_at()) AS event
JOIN public.lease_event_detail AS detail USING (event_id)
JOIN public.lease_contract_item AS item ON item.lease_contract_item_id = event.lease_contract_item_id
JOIN public.lease_contracts_as_of(public.demo_snapshot_at()) AS contract ON contract.contract_id = item.contract_id
JOIN public.storage_project AS project ON project.project_id = contract.project_id
WHERE item.recorded_at <= public.demo_snapshot_at() AND project.recorded_at <= public.demo_snapshot_at();

CREATE FUNCTION public.lease_item_state_as_of(cutoff timestamptz) RETURNS TABLE (
    lease_contract_item_id text, contract_id text, pack_id text, line_no bigint,
    planned_start_at timestamptz, planned_end_at timestamptz, cancelled_at timestamptz,
    cancel_reason text, data_origin text, recorded_at timestamptz, source_ref text,
    contract_status text, project_id text, purpose_id bigint, lessor_org_id text, lessee_org_id text,
    confirmed_at timestamptz, closed_at timestamptz, contract_cancelled_at timestamptz,
    actual_handover_at timestamptz, actual_return_at timestamptz, effective_out_event_id text,
    effective_return_event_id text, item_status text, overdue integer, reservation_is_effective integer,
    effective_reserved_end_at timestamptz, snapshot_at timestamptz
) LANGUAGE sql STABLE STRICT AS $$
WITH latest_events AS (
    SELECT DISTINCT ON (e.lease_contract_item_id, e.event_type) e.*
    FROM public.effective_lease_events_as_of(cutoff) e
    ORDER BY e.lease_contract_item_id, e.event_type, e.occurred_at DESC, e.recorded_at DESC, e.event_id COLLATE "C" DESC
), states AS (
    SELECT i.lease_contract_item_id, i.contract_id, i.pack_id, i.line_no, i.planned_start_at, i.planned_end_at,
        CASE WHEN i.cancelled_at <= cutoff THEN i.cancelled_at END AS cancelled_at,
        CASE WHEN i.cancelled_at <= cutoff THEN i.cancel_reason END AS cancel_reason,
        i.data_origin, i.recorded_at, i.source_ref, c.status AS contract_status, c.project_id, p.purpose_id,
        c.lessor_org_id, c.lessee_org_id, c.confirmed_at, c.closed_at, c.cancelled_at AS contract_cancelled_at,
        handover.occurred_at AS actual_handover_at, returned.occurred_at AS actual_return_at,
        handover.event_id AS effective_out_event_id, returned.event_id AS effective_return_event_id,
        CASE WHEN i.cancelled_at <= cutoff OR c.status = 'cancelled' THEN 'cancelled'
             WHEN handover.event_id IS NOT NULL AND returned.event_id IS NOT NULL THEN 'returned'
             WHEN handover.event_id IS NOT NULL THEN 'on_lease'
             WHEN c.status = 'draft' THEN 'draft' ELSE 'reserved' END AS item_status
    FROM public.lease_contract_item i
    JOIN public.lease_contracts_as_of(cutoff) c ON c.contract_id = i.contract_id
    JOIN public.storage_project p ON p.project_id = c.project_id
    LEFT JOIN latest_events handover ON handover.lease_contract_item_id = i.lease_contract_item_id AND handover.event_type = 'lease_out'
    LEFT JOIN latest_events returned ON returned.lease_contract_item_id = i.lease_contract_item_id AND returned.event_type = 'lease_return'
    WHERE i.recorded_at <= cutoff AND p.recorded_at <= cutoff
)
SELECT s.*, (s.item_status = 'on_lease' AND cutoff >= s.planned_end_at)::integer,
    (s.contract_status IN ('confirmed', 'closed') AND s.cancelled_at IS NULL)::integer,
    CASE WHEN s.contract_status IN ('confirmed', 'closed') AND s.cancelled_at IS NULL
        THEN least(s.actual_return_at, s.planned_end_at) END, cutoff
FROM states s
$$;

CREATE OR REPLACE VIEW public.v_part5_item_state AS
-- Preserve the previous view's stable public column order and ID collations.
SELECT s.lease_contract_item_id, s.contract_id, s.pack_id, s.line_no, s.planned_start_at, s.planned_end_at,
    s.cancelled_at, s.cancel_reason, s.data_origin, s.recorded_at, s.source_ref, s.contract_status,
    s.project_id, s.purpose_id, s.lessor_org_id, s.lessee_org_id, s.confirmed_at, s.closed_at,
    s.contract_cancelled_at, s.actual_handover_at, s.actual_return_at,
    s.effective_out_event_id COLLATE "C" AS effective_out_event_id,
    s.effective_return_event_id COLLATE "C" AS effective_return_event_id,
    s.item_status, s.overdue, s.reservation_is_effective, s.effective_reserved_end_at, s.snapshot_at
FROM public.lease_item_state_as_of(public.demo_snapshot_at()) s;

CREATE OR REPLACE VIEW public.v_part5_contract_summary AS
SELECT contract.*, summary.*
FROM public.lease_contracts_as_of(public.demo_snapshot_at()) AS contract
CROSS JOIN LATERAL (
    SELECT count(*) AS item_count,
        count(*) FILTER (WHERE item.item_status = 'cancelled') AS cancelled_item_count,
        count(*) FILTER (WHERE item.item_status = 'returned') AS returned_item_count,
        count(*) FILTER (WHERE item.item_status = 'on_lease') AS on_lease_item_count,
        count(*) FILTER (WHERE item.item_status = 'reserved') AS reserved_item_count,
        coalesce(sum(item.overdue), 0) AS overdue_item_count,
        min(item.planned_start_at) AS first_planned_start_at, max(item.planned_end_at) AS last_planned_end_at,
        max(item.actual_return_at) AS last_actual_return_at
    FROM public.v_part5_item_state item WHERE item.contract_id = contract.contract_id
) summary;

CREATE OR REPLACE VIEW public.v_part5_handover_alerts AS
SELECT upcoming.lease_contract_item_id, blocking.lease_contract_item_id AS blocking_item_id,
    upcoming.pack_id, 'overdue_blocks_reserved_handover'::text AS alert_type
FROM public.v_part5_item_state AS upcoming
JOIN public.v_part5_item_state AS blocking ON blocking.pack_id = upcoming.pack_id
    AND blocking.lease_contract_item_id <> upcoming.lease_contract_item_id
WHERE upcoming.item_status = 'reserved'
    AND blocking.item_status = 'on_lease'
    AND blocking.overdue = 1
    AND upcoming.planned_start_at >= blocking.planned_end_at;

CREATE OR REPLACE VIEW public.v_part5_pack_rental_gate AS
WITH snapshot AS (
    SELECT public.demo_snapshot_at() AS snapshot_at
), latest AS (
    SELECT DISTINCT ON (release.pack_id) release.*
    FROM public.service_release AS release CROSS JOIN snapshot
    WHERE release.decided_at <= snapshot.snapshot_at AND release.recorded_at <= snapshot.snapshot_at
    ORDER BY release.pack_id, release.decided_at DESC, release.release_code COLLATE "C" DESC
), member_states AS (
    SELECT member.pack_id,
        member.joined_at <= snapshot.snapshot_at
            AND (member.removed_at IS NULL OR member.removed_at > snapshot.snapshot_at) AS present_at_snapshot,
        public.pack_member_present(member.joined_at, member.removed_at, member.join_order, member.remove_order,
            latest.composition_as_of, latest.composition_order) AS present_at_release
    FROM public.battery_pack_unit AS member
    LEFT JOIN latest ON latest.pack_id = member.pack_id
    CROSS JOIN snapshot
    WHERE member.recorded_at <= snapshot.snapshot_at
), composition AS (
    -- Each membership row is one installation, so matching sets require matching presence for every row.
    SELECT pack_id,
        count(*) FILTER (WHERE present_at_snapshot) AS current_member_count,
        bool_or(present_at_snapshot IS DISTINCT FROM present_at_release) AS composition_changed
    FROM member_states
    GROUP BY pack_id
), occupancy AS (
    SELECT pack_id, count(*) AS actual_occupancy_count
    FROM public.v_part5_item_state
    WHERE item_status = 'on_lease'
    GROUP BY pack_id
), gates AS (
    SELECT pack.pack_id, pack.pack_code, pack.business_status, pack.status_reason,
        pack.current_owner_org_id, pack.ownership_status, latest.release_code AS latest_release_code,
        latest.purpose_id AS latest_purpose_id, latest.decision_result AS latest_decision_result,
        latest.decided_at AS latest_decided_at, latest.use_restrictions,
        coalesce(composition.current_member_count, 0) AS current_member_count,
        coalesce(occupancy.actual_occupancy_count, 0) AS actual_occupancy_count,
        CASE
            WHEN pack.current_owner_org_id IS NULL OR pack.ownership_status <> 'verified' THEN 'owner_unverified'
            WHEN pack.business_status <> 'available' THEN 'business_unavailable'
            WHEN latest.release_code IS NULL OR latest.decision_result <> 'allowed' THEN 'no_allowed_release'
            WHEN latest.use_restrictions IS NOT NULL THEN 'restrictions_require_review'
            WHEN composition.composition_changed THEN 'composition_changed'
            -- The source gate checks for members and qualifying evidence together.
            WHEN coalesce(composition.current_member_count, 0) = 0 OR NOT EXISTS (
                SELECT 1
                FROM public.service_release_inspection AS evidence
                JOIN public.pack_inspection AS inspection ON inspection.inspection_code = evidence.inspection_code
                WHERE evidence.release_code = latest.release_code
                    AND inspection.pack_id = pack.pack_id
                    AND inspection.composition_as_of = latest.composition_as_of
                    AND inspection.composition_order IS NOT DISTINCT FROM latest.composition_order
                    AND inspection.inspection_result IN ('pass', 'pass_with_observation')
                    AND inspection.inspected_at <= latest.decided_at
                    AND inspection.recorded_at <= public.demo_snapshot_at()
            ) THEN 'release_or_evidence_inapplicable'
            WHEN occupancy.actual_occupancy_count > 0 THEN 'actual_occupied'
            WHEN EXISTS (
                SELECT 1
                FROM public.v_part5_effective_lease_events AS event
                WHERE event.battery_pack_id = pack.pack_id
                    AND event.event_type = 'lease_return'
                    AND event.occurred_at > latest.decided_at
            ) THEN 'return_requires_part4_review'
            ELSE 'candidate'
        END AS rental_gate
    FROM public.battery_pack AS pack
    LEFT JOIN latest ON latest.pack_id = pack.pack_id
    LEFT JOIN composition ON composition.pack_id = pack.pack_id
    LEFT JOIN occupancy ON occupancy.pack_id = pack.pack_id
    WHERE pack.recorded_at <= public.demo_snapshot_at() AND (pack.formed_at IS NULL OR pack.formed_at <= public.demo_snapshot_at())
)
SELECT gates.*, CASE WHEN rental_gate = 'candidate' THEN 1 ELSE 0 END AS can_rent_now, snapshot_at
FROM gates CROSS JOIN snapshot;

CREATE OR REPLACE VIEW public.v_part5_reservation_conflicts AS
SELECT first.lease_contract_item_id AS item_a_id, second.lease_contract_item_id AS item_b_id,
    first.pack_id, first.planned_start_at AS start_a, first.effective_reserved_end_at AS end_a,
    second.planned_start_at AS start_b, second.effective_reserved_end_at AS end_b
FROM public.v_part5_item_state AS first
JOIN public.v_part5_item_state AS second ON second.pack_id = first.pack_id
    AND first.lease_contract_item_id COLLATE "C" < second.lease_contract_item_id COLLATE "C"
WHERE first.reservation_is_effective = 1 AND second.reservation_is_effective = 1
    AND first.planned_start_at < second.effective_reserved_end_at
    AND second.planned_start_at < first.effective_reserved_end_at;
