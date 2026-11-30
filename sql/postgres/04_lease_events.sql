-- Replacing the previous CHECK also validates existing cancellation reasons.
ALTER TABLE public.lease_contract_item
    DROP CONSTRAINT IF EXISTS lease_contract_item_cancellation_check,
    ADD CONSTRAINT lease_contract_item_cancellation_check CHECK (
        (cancelled_at IS NULL AND cancel_reason IS NULL)
        OR (cancelled_at IS NOT NULL AND cancelled_at >= recorded_at
            AND btrim(COALESCE(cancel_reason, '')) <> '')
    );

-- Corrections append a new parent/detail pair. Their strictly increasing recording
-- times and UNIQUE predecessor prevent cycles and branching, including bulk loads.
CREATE FUNCTION public.reject_lease_history_change() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE check_violation USING CONSTRAINT = 'lease_history_append_only',
        MESSAGE = 'Append a correction to change a lease event';
END;
$$;

CREATE TRIGGER lease_detail_append_only BEFORE UPDATE OR DELETE ON public.lease_event_detail
FOR EACH ROW EXECUTE FUNCTION public.reject_lease_history_change();

CREATE TRIGGER lease_parent_append_only_update BEFORE UPDATE ON public.lifecycle_event
FOR EACH ROW WHEN (OLD.event_type IN ('lease_out', 'lease_return')
                   OR NEW.event_type IN ('lease_out', 'lease_return'))
EXECUTE FUNCTION public.reject_lease_history_change();

CREATE TRIGGER lease_parent_append_only_delete BEFORE DELETE ON public.lifecycle_event
FOR EACH ROW WHEN (OLD.event_type IN ('lease_out', 'lease_return'))
EXECUTE FUNCTION public.reject_lease_history_change();

-- Evaluate the entire effective history of this pack, independently of the classroom
-- snapshot clock. A late correction to a return may invalidate a later handover.
CREATE FUNCTION public.check_actual_lease_periods(target_pack text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    conflict text;
BEGIN
    WITH facts AS (
        SELECT e.lease_contract_item_id AS item, e.event_type, e.occurred_at, r.decided_at
        FROM public.lifecycle_event e
        JOIN public.lease_event_detail d ON d.event_id = e.event_id
        LEFT JOIN public.service_release r ON r.release_code = d.release_code
        WHERE e.battery_pack_id = target_pack
          AND NOT EXISTS (SELECT 1 FROM public.lease_event_detail s WHERE s.supersedes_event_id = e.event_id)
    ), periods AS (
        SELECT item,
            count(*) FILTER (WHERE event_type = 'lease_out') AS outgoing,
            count(*) FILTER (WHERE event_type = 'lease_return') AS incoming,
            max(occurred_at) FILTER (WHERE event_type = 'lease_out') AS handed,
            max(occurred_at) FILTER (WHERE event_type = 'lease_return') AS returned,
            max(decided_at) FILTER (WHERE event_type = 'lease_out') AS released
        FROM facts GROUP BY item
    )
    SELECT CASE
        WHEN EXISTS (SELECT FROM periods WHERE outgoing > 1 OR incoming > 1)
            THEN 'lease_event_unique_effective_fact'
        WHEN EXISTS (SELECT FROM periods WHERE outgoing <> 1 OR returned < handed)
            THEN 'lease_event_return_order'
        WHEN EXISTS (
            SELECT FROM periods a JOIN periods b ON a.item < b.item
            WHERE a.handed IS DISTINCT FROM a.returned AND b.handed IS DISTINCT FROM b.returned
              AND (b.returned IS NULL OR a.handed < b.returned)
              AND (a.returned IS NULL OR b.handed < a.returned)
        ) THEN 'lease_actual_occupancy_no_overlap'
        WHEN EXISTS (
            SELECT FROM periods prior JOIN periods later ON later.item <> prior.item
            WHERE prior.returned <= later.handed AND prior.returned > later.released
        ) THEN 'lease_handover_review_after_return'
    END INTO conflict;

    IF conflict = 'lease_actual_occupancy_no_overlap' THEN
        RAISE exclusion_violation USING CONSTRAINT = conflict, MESSAGE = 'Actual lease periods overlap';
    ELSIF conflict IS NOT NULL THEN
        RAISE check_violation USING CONSTRAINT = conflict, MESSAGE = conflict;
    END IF;
END;
$$;

-- Validate only the newly recorded handover against its release and dated evidence.
-- Finishing a rental does not reapply today's operational status to an earlier handover.
CREATE FUNCTION public.check_handover_evidence(
    target_pack text, target_purpose bigint, permission_code text, handed_at timestamptz, remarks text
) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    permission public.service_release%ROWTYPE;
BEGIN
    SELECT * INTO permission FROM public.service_release WHERE release_code = permission_code;
    IF NOT FOUND OR permission.pack_id <> target_pack OR permission.purpose_id <> target_purpose
       OR permission.decision_result <> 'allowed' OR permission.decided_at > handed_at
       OR (permission.use_restrictions IS NOT NULL AND btrim(coalesce(remarks, '')) = '')
       OR EXISTS (
           SELECT FROM public.service_release later
           WHERE later.pack_id = target_pack AND later.purpose_id = target_purpose
             AND later.decision_result IN ('deferred', 'rejected')
             AND later.decided_at > permission.decided_at AND later.decided_at <= handed_at
       ) OR NOT EXISTS (
           SELECT FROM public.service_release_inspection link
           JOIN public.pack_inspection proof ON proof.inspection_code = link.inspection_code
           WHERE link.release_code = permission_code AND proof.pack_id = target_pack
             AND proof.composition_as_of = permission.composition_as_of
             AND proof.composition_order IS NOT DISTINCT FROM permission.composition_order
             AND proof.inspected_at <= permission.decided_at
             AND proof.inspection_result IN ('pass', 'pass_with_observation')
       ) THEN
        RAISE check_violation USING CONSTRAINT = 'lease_handover_release_evidence',
            MESSAGE = 'Handover requires an applicable allowed release and passing prior inspection';
    END IF;

    IF NOT (
        WITH membership AS (
            SELECT public.pack_member_present(m.joined_at, m.removed_at, m.join_order, m.remove_order,
                                              handed_at) AS at_handover,
                   public.pack_member_present(m.joined_at, m.removed_at, m.join_order, m.remove_order,
                                              permission.composition_as_of, permission.composition_order) AS at_release
            FROM public.battery_pack_unit m WHERE m.pack_id = target_pack
        )
        SELECT count(*) FILTER (WHERE at_handover) > 0 AND bool_and(at_handover = at_release) FROM membership
    ) THEN
        RAISE check_violation USING CONSTRAINT = 'lease_handover_composition',
            MESSAGE = 'The handed-over pack must have the same nonempty composition as the release';
    END IF;
END;
$$;

-- Historical audits have the final contract/asset records, not the mutable state
-- at handover. All event and evidence checks still apply. Live triggers always pass false.
CREATE FUNCTION public.check_lease_event_pair(target_event_id text, historical_import boolean) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    fact public.lifecycle_event%ROWTYPE;
    detail public.lease_event_detail%ROWTYPE;
    item public.lease_contract_item%ROWTYPE;
    contract public.lease_contract%ROWTYPE;
    pack public.battery_pack%ROWTYPE;
    purpose bigint;
BEGIN
    SELECT * INTO fact FROM public.lifecycle_event WHERE event_id = target_event_id;
    SELECT * INTO detail FROM public.lease_event_detail WHERE event_id = target_event_id;
    IF fact.event_type IS NULL OR fact.event_type NOT IN ('lease_out', 'lease_return')
       OR detail.event_id IS NULL THEN
        RAISE check_violation USING CONSTRAINT = 'lease_event_required_pair',
            MESSAGE = 'A lease fact requires a matching handover or return parent and detail';
    END IF;

    -- Competing handovers version the same pack row before reading its effective
    -- periods. Read committed sees the winner; higher isolation detects a stale write.
    IF historical_import THEN
        SELECT * INTO STRICT pack FROM public.battery_pack WHERE pack_id = fact.battery_pack_id FOR SHARE;
    ELSE
        UPDATE public.battery_pack SET source_ref = source_ref WHERE pack_id = fact.battery_pack_id
        RETURNING * INTO STRICT pack;
    END IF;
    SELECT * INTO STRICT item FROM public.lease_contract_item WHERE lease_contract_item_id = fact.lease_contract_item_id FOR SHARE;
    SELECT * INTO STRICT contract FROM public.lease_contract WHERE contract_id = item.contract_id FOR SHARE;
    SELECT purpose_id INTO STRICT purpose FROM public.storage_project WHERE project_id = contract.project_id FOR SHARE;

    IF item.cancelled_at IS NOT NULL OR contract.status NOT IN ('confirmed','closed')
       OR fact.actor_org_id IS NULL OR fact.data_origin <> 'synthetic'
       OR fact.occurred_at IS NULL OR fact.recorded_at < fact.occurred_at
       OR fact.occurred_at < contract.confirmed_at OR fact.occurred_at > contract.closed_at THEN
        RAISE check_violation USING CONSTRAINT = 'lease_event_contract_and_time',
            MESSAGE = 'Lease fact requires an authorised item, actor and consistent event times';
    END IF;
    IF detail.supersedes_event_id IS NOT NULL AND NOT EXISTS (
        SELECT FROM public.lifecycle_event predecessor
        WHERE predecessor.event_id = detail.supersedes_event_id
          AND (predecessor.event_type, predecessor.battery_pack_id, predecessor.lease_contract_item_id)
              = (fact.event_type, fact.battery_pack_id, fact.lease_contract_item_id)
          AND predecessor.recorded_at < fact.recorded_at
    ) THEN
        RAISE check_violation USING CONSTRAINT = 'lease_event_correction_identity',
            MESSAGE = 'A correction keeps the item, pack and event type and must be recorded later';
    END IF;

    IF fact.event_type = 'lease_out' THEN
        IF fact.occurred_at < item.planned_start_at OR fact.occurred_at >= item.planned_end_at THEN
            RAISE check_violation USING CONSTRAINT = 'lease_handover_within_plan',
                MESSAGE = 'Handover must occur in the booked half-open interval';
        END IF;
        -- A historical correction retains the original item, pack and event type.
        -- The current owner/status applies to a new handover, not a correction.
        IF NOT historical_import AND detail.supersedes_event_id IS NULL AND
           (pack.current_owner_org_id IS DISTINCT FROM contract.lessor_org_id OR
            pack.ownership_status <> 'verified' OR pack.business_status <> 'available') THEN
            RAISE check_violation USING CONSTRAINT = 'lease_handover_owner_status',
                MESSAGE = 'The lessor must be the verified owner of an available pack';
        END IF;
        PERFORM public.check_handover_evidence(pack.pack_id, purpose, detail.release_code, fact.occurred_at, detail.notes);
    ELSE
        IF fact.occurred_at < item.planned_end_at AND btrim(coalesce(detail.notes, '')) = '' THEN
            RAISE check_violation USING CONSTRAINT = 'lease_early_return_reason', MESSAGE = 'Early return requires a reason';
        END IF;
        IF detail.release_code IS NOT NULL AND NOT EXISTS (
            SELECT FROM public.service_release r WHERE r.release_code = detail.release_code
              AND r.pack_id = pack.pack_id AND r.purpose_id = purpose
        ) THEN
            RAISE check_violation USING CONSTRAINT = 'lease_return_release_target', MESSAGE = 'Return release has the wrong pack or purpose';
        END IF;
    END IF;
    PERFORM public.check_actual_lease_periods(pack.pack_id);
END;
$$;

-- Record the open/closed decision as soon as both halves exist. The share
-- lock orders this decision against another session closing the same contract.
-- A later close in THIS transaction is legal; final checks use the close time.
CREATE FUNCTION public.check_lease_event_booking_open() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    booking_status text;
BEGIN
    SELECT c.status INTO booking_status FROM public.lifecycle_event e
    JOIN public.lease_event_detail d ON d.event_id = e.event_id
    JOIN public.lease_contract_item i ON i.lease_contract_item_id = e.lease_contract_item_id
    JOIN public.lease_contract c ON c.contract_id = i.contract_id
    WHERE e.event_id = NEW.event_id AND d.supersedes_event_id IS NULL
      AND e.event_type IN ('lease_out', 'lease_return')
    FOR SHARE OF c;
    IF booking_status = 'closed' THEN
        RAISE check_violation USING CONSTRAINT = 'lease_event_contract_and_time',
            MESSAGE = 'Closed contracts only accept corrections to previously recorded lease facts';
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER lease_parent_check_booking_open AFTER INSERT ON public.lifecycle_event
FOR EACH ROW WHEN (NEW.event_type IN ('lease_out','lease_return'))
EXECUTE FUNCTION public.check_lease_event_booking_open();

CREATE TRIGGER lease_detail_check_booking_open AFTER INSERT ON public.lease_event_detail
FOR EACH ROW WHEN (NEW.supersedes_event_id IS NULL)
EXECUTE FUNCTION public.check_lease_event_booking_open();

CREATE FUNCTION public.validate_lease_event_pair() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM public.check_lease_event_pair(NEW.event_id, false);
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER lease_parent_requires_detail AFTER INSERT ON public.lifecycle_event
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.event_type IN ('lease_out','lease_return'))
EXECUTE FUNCTION public.validate_lease_event_pair();

CREATE CONSTRAINT TRIGGER lease_detail_requires_lease_parent AFTER INSERT ON public.lease_event_detail
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.validate_lease_event_pair();
