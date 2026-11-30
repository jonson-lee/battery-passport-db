-- Use the effective leaves of the full recorded event history. A later return
-- closes the interval even when both facts are beyond the classroom snapshot.
CREATE FUNCTION public.pack_actual_occupancy(target_pack text)
RETURNS TABLE (lease_item text, lessor text, occupied tstzrange)
LANGUAGE sql STABLE STRICT AS $$
    SELECT s.lease_contract_item_id, s.lessor_org_id,
           tstzrange(s.actual_handover_at, s.actual_return_at, '[)')
    FROM public.lease_item_state_as_of('infinity') AS s
    WHERE s.pack_id = target_pack AND s.actual_handover_at IS NOT NULL
        -- The event-pair constraint reports invalid/unpaired dates separately.
        AND (s.actual_return_at IS NULL OR s.actual_return_at > s.actual_handover_at)
$$;

CREATE FUNCTION public.guard_occupied_pack_owner() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    -- A posted future-dated return does not free ownership during the actual
    -- interval. With no recorded return the outstanding handover stays frozen.
    IF EXISTS (SELECT FROM public.pack_actual_occupancy(NEW.pack_id)
               WHERE upper_inf(occupied) OR occupied @> statement_timestamp()) THEN
        RAISE check_violation USING CONSTRAINT = 'occupied_pack_owner_immutable',
            MESSAGE = 'Record the actual return before changing the owner or verification status';
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER occupied_pack_owner_check
AFTER UPDATE OF current_owner_org_id, ownership_status ON public.battery_pack
FOR EACH ROW WHEN ((OLD.current_owner_org_id, OLD.ownership_status)
                   IS DISTINCT FROM (NEW.current_owner_org_id, NEW.ownership_status))
EXECUTE FUNCTION public.guard_occupied_pack_owner();

CREATE FUNCTION public.guard_occupied_pack_member() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    target_pack text;
    before_span tstzrange;
    after_span tstzrange;
    changed_identity boolean;
BEGIN
    changed_identity := TG_OP = 'UPDATE' AND
        (OLD.pack_unit_id, OLD.unit_id, OLD.occurrence_no, OLD.position_code, OLD.assessment_id,
         OLD.join_order, OLD.remove_order) IS DISTINCT FROM
        (NEW.pack_unit_id, NEW.unit_id, NEW.occurrence_no, NEW.position_code, NEW.assessment_id,
         NEW.join_order, NEW.remove_order);
    IF TG_OP = 'UPDATE' AND NOT changed_identity AND
        (OLD.pack_id, OLD.joined_at, OLD.removed_at) IS NOT DISTINCT FROM
        (NEW.pack_id, NEW.joined_at, NEW.removed_at) THEN
        RETURN NULL;
    END IF;

    -- Moving a row protects both packs. The row version serializes edits with
    -- actual handover/corrections and detects stale repeatable-read snapshots.
    FOR target_pack IN SELECT DISTINCT p FROM unnest(ARRAY[OLD.pack_id, NEW.pack_id]) ids(p)
                       WHERE p IS NOT NULL ORDER BY p LOOP
        UPDATE public.battery_pack SET source_ref = source_ref WHERE pack_id = target_pack;
        before_span := CASE WHEN OLD.pack_id = target_pack
                            THEN tstzrange(OLD.joined_at, OLD.removed_at, '[)') ELSE 'empty'::tstzrange END;
        after_span := CASE WHEN NEW.pack_id = target_pack
                           THEN tstzrange(NEW.joined_at, NEW.removed_at, '[)') ELSE 'empty'::tstzrange END;
        IF EXISTS (
            SELECT FROM public.pack_actual_occupancy(target_pack) AS a
            WHERE (a.occupied * before_span) <> (a.occupied * after_span)
               OR (changed_identity AND a.occupied && before_span)
        ) THEN
            RAISE check_violation USING CONSTRAINT = 'occupied_pack_membership_immutable',
                MESSAGE = 'This edit changes a member during an actual rental';
        END IF;
    END LOOP;
    RETURN NULL;
END;
$$;

CREATE TRIGGER occupied_pack_membership_check
AFTER INSERT OR UPDATE OR DELETE ON public.battery_pack_unit
FOR EACH ROW EXECUTE FUNCTION public.guard_occupied_pack_member();

-- Reverse direction for a handover or correction covering already-recorded
-- composition changes. A member can already be present at handover or leave at
-- the instant of return. Closed rentals have no authoritative owner-at-time
-- history to compare against the present-day owner.
CREATE FUNCTION public.validate_occupied_pack(target_pack text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (
        SELECT FROM public.pack_actual_occupancy(target_pack) a
        JOIN public.battery_pack p ON p.pack_id = target_pack
        WHERE (upper_inf(a.occupied) OR a.occupied @> statement_timestamp())
          AND (p.current_owner_org_id IS DISTINCT FROM a.lessor
                                          OR p.ownership_status <> 'verified')
    ) THEN
        RAISE check_violation USING CONSTRAINT = 'occupied_pack_verified_lessor',
            MESSAGE = 'An outstanding handover requires the verified lessor to remain the pack owner';
    END IF;
    IF EXISTS (
        SELECT FROM public.pack_actual_occupancy(target_pack) a
        JOIN public.battery_pack_unit m ON m.pack_id = target_pack
        WHERE (m.joined_at > lower(a.occupied) AND a.occupied @> m.joined_at)
           OR (m.removed_at > lower(a.occupied) AND a.occupied @> m.removed_at)
    ) THEN
        RAISE check_violation USING CONSTRAINT = 'lease_period_keeps_composition',
            MESSAGE = 'An actual rental would contain a previously recorded member change';
    END IF;
END;
$$;

CREATE FUNCTION public.check_lease_fact_occupied_pack() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    target_pack text;
BEGIN
    SELECT e.battery_pack_id INTO target_pack FROM public.lifecycle_event e
    WHERE e.event_id = NEW.event_id AND e.event_type IN ('lease_out','lease_return');
    IF target_pack IS NOT NULL THEN
        UPDATE public.battery_pack SET source_ref = source_ref WHERE pack_id = target_pack;
        PERFORM public.validate_occupied_pack(target_pack);
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER occupied_pack_after_lease_parent AFTER INSERT ON public.lifecycle_event
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.event_type IN ('lease_out','lease_return'))
EXECUTE FUNCTION public.check_lease_fact_occupied_pack();

CREATE CONSTRAINT TRIGGER occupied_pack_after_lease_detail AFTER INSERT ON public.lease_event_detail
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.check_lease_fact_occupied_pack();
