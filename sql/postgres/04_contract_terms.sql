-- Effective events, rather than the fixed classroom snapshot, decide completion.
-- This function also checks already-closed contracts during migration.
CREATE FUNCTION public.check_contract_completion(target_contract text, close_time timestamptz) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    all_finished boolean;
    any_returned boolean;
BEGIN
    WITH item_facts AS (
        SELECT i.lease_contract_item_id, i.cancelled_at,
            max(e.occurred_at) FILTER (WHERE e.event_type = 'lease_out') AS handed_at,
            max(e.occurred_at) FILTER (WHERE e.event_type = 'lease_return') AS returned_at
        FROM public.lease_contract_item AS i
        LEFT JOIN (
            SELECT p.lease_contract_item_id, p.event_type, p.occurred_at
            FROM public.lifecycle_event AS p JOIN public.lease_event_detail AS d USING (event_id)
            WHERE NOT EXISTS (SELECT 1 FROM public.lease_event_detail AS correction
                              WHERE correction.supersedes_event_id = d.event_id)
        ) AS e ON e.lease_contract_item_id = i.lease_contract_item_id
        WHERE i.contract_id = target_contract
        GROUP BY i.lease_contract_item_id, i.cancelled_at
    )
    SELECT bool_and((cancelled_at IS NOT NULL AND cancelled_at <= close_time)
                    OR (handed_at IS NOT NULL AND returned_at IS NOT NULL AND returned_at <= close_time)),
           bool_or(handed_at IS NOT NULL AND returned_at IS NOT NULL)
    INTO all_finished, any_returned FROM item_facts;
    IF close_time IS NULL OR all_finished IS DISTINCT FROM true OR any_returned IS DISTINCT FROM true THEN
        RAISE check_violation USING CONSTRAINT = 'lease_contract_completion',
            MESSAGE = 'Closing requires a returned rental and every line finished by the close time';
    END IF;
END;
$$;

CREATE FUNCTION public.guard_contract_terms() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'draft' THEN
            RAISE check_violation USING CONSTRAINT = 'lease_contract_start_draft', MESSAGE = 'New contracts start in draft';
        END IF;
        RETURN NEW;
    ELSIF TG_OP = 'DELETE' THEN
        IF OLD.status <> 'draft' THEN
            RAISE check_violation USING CONSTRAINT = 'lease_contract_formal_delete', MESSAGE = 'Keep formal and cancelled contracts';
        END IF;
        RETURN OLD;
    END IF;
    IF NEW IS NOT DISTINCT FROM OLD THEN
        RETURN NEW;
    END IF;
    IF NEW.status <> OLD.status AND NOT (
        (OLD.status = 'draft' AND NEW.status IN ('confirmed','cancelled')) OR
        (OLD.status = 'confirmed' AND NEW.status IN ('closed','cancelled'))
    ) THEN
        RAISE check_violation USING CONSTRAINT = 'lease_contract_state_transition', MESSAGE = 'Invalid contract status transition';
    END IF;
    IF OLD.status <> 'draft' AND
       (OLD.contract_id, OLD.contract_no, OLD.project_id, OLD.lessor_org_id, OLD.lessee_org_id,
        OLD.data_origin, OLD.recorded_at, OLD.source_ref) IS DISTINCT FROM
       (NEW.contract_id, NEW.contract_no, NEW.project_id, NEW.lessor_org_id, NEW.lessee_org_id,
        NEW.data_origin, NEW.recorded_at, NEW.source_ref) THEN
        RAISE check_violation USING CONSTRAINT = 'lease_contract_terms_frozen', MESSAGE = 'Formal contract terms are immutable';
    END IF;
    IF NEW.confirmed_at IS DISTINCT FROM OLD.confirmed_at AND NOT (OLD.status = 'draft' AND NEW.status = 'confirmed') THEN
        RAISE check_violation USING CONSTRAINT = 'lease_contract_terms_frozen', MESSAGE = 'Only confirmation sets the confirmation time';
    END IF;
    IF OLD.status IN ('closed','cancelled') AND
       (OLD.closed_at, OLD.cancelled_at, OLD.cancel_reason) IS DISTINCT FROM
       (NEW.closed_at, NEW.cancelled_at, NEW.cancel_reason) THEN
        RAISE check_violation USING CONSTRAINT = 'lease_contract_terminal_frozen', MESSAGE = 'A terminal contract retains its terminal facts';
    END IF;
    IF OLD.status = 'draft' AND NEW.status = 'confirmed' AND NOT EXISTS (
        SELECT 1 FROM public.lease_contract WHERE project_id = NEW.project_id AND confirmed_at IS NOT NULL
    ) THEN
        -- The first confirmation serializes with any concurrent change of project
        -- identity, operator or purpose. Existing formal history cannot disappear.
        UPDATE public.storage_project SET source_ref = source_ref WHERE project_id = NEW.project_id;
    END IF;
    IF OLD.status <> 'cancelled' AND NEW.status = 'cancelled' AND EXISTS (
        SELECT 1 FROM public.lease_contract_item i JOIN public.lifecycle_event e USING (lease_contract_item_id)
        WHERE i.contract_id = OLD.contract_id AND e.event_type = 'lease_out'
    ) THEN
        RAISE check_violation USING CONSTRAINT = 'lease_contract_used_cancellation', MESSAGE = 'A contract with a handover cannot be cancelled';
    END IF;
    IF OLD.status = 'confirmed' AND NEW.status = 'closed' THEN
        PERFORM public.check_contract_completion(OLD.contract_id, NEW.closed_at);
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER lease_contract_guard_terms BEFORE INSERT OR UPDATE OR DELETE ON public.lease_contract
FOR EACH ROW EXECUTE FUNCTION public.guard_contract_terms();

CREATE FUNCTION public.guard_contract_item_terms() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    parent_id text;
    parent_status text;
    confirmation_time timestamptz;
    prior_status text;
    prior_confirmation_time timestamptz;
    next_status text;
BEGIN
    -- Item changes version their parent at write time. A confirmation cannot
    -- commit between the draft check and the child write. Lock both ends of a move.
    FOR parent_id IN
        SELECT DISTINCT code FROM unnest(ARRAY[
            CASE WHEN TG_OP <> 'INSERT' THEN OLD.contract_id END,
            CASE WHEN TG_OP <> 'DELETE' THEN NEW.contract_id END
        ]) AS parents(code) WHERE code IS NOT NULL ORDER BY code
    LOOP
        UPDATE public.lease_contract SET source_ref = source_ref WHERE contract_id = parent_id
        RETURNING status, confirmed_at INTO parent_status, confirmation_time;
        IF TG_OP <> 'INSERT' AND parent_id = OLD.contract_id THEN
            prior_status := parent_status;
            prior_confirmation_time := confirmation_time;
        END IF;
        IF TG_OP <> 'DELETE' AND parent_id = NEW.contract_id THEN next_status := parent_status; END IF;
    END LOOP;
    IF TG_OP = 'INSERT' THEN
        IF next_status <> 'draft' THEN
            RAISE check_violation USING CONSTRAINT = 'lease_item_draft_only', MESSAGE = 'Add lines only to a draft';
        END IF;
        RETURN NEW;
    ELSIF TG_OP = 'DELETE' THEN
        IF prior_status <> 'draft' THEN
            RAISE check_violation USING CONSTRAINT = 'lease_item_draft_only', MESSAGE = 'Delete lines only from a draft';
        END IF;
        RETURN OLD;
    END IF;
    IF prior_status <> 'draft' AND
       (OLD.lease_contract_item_id, OLD.contract_id, OLD.pack_id, OLD.line_no, OLD.planned_start_at,
        OLD.planned_end_at, OLD.data_origin, OLD.recorded_at, OLD.source_ref) IS DISTINCT FROM
       (NEW.lease_contract_item_id, NEW.contract_id, NEW.pack_id, NEW.line_no, NEW.planned_start_at,
        NEW.planned_end_at, NEW.data_origin, NEW.recorded_at, NEW.source_ref) THEN
        RAISE check_violation USING CONSTRAINT = 'lease_item_terms_frozen', MESSAGE = 'Formal line identity and planned terms are immutable';
    END IF;
    IF NEW.contract_id <> OLD.contract_id AND next_status <> 'draft' THEN
        RAISE check_violation USING CONSTRAINT = 'lease_item_draft_only', MESSAGE = 'Move a line only into a draft';
    END IF;
    IF (NEW.cancelled_at, NEW.cancel_reason) IS DISTINCT FROM (OLD.cancelled_at, OLD.cancel_reason) THEN
        IF OLD.cancelled_at IS NOT NULL OR prior_status IN ('closed','cancelled') THEN
            RAISE check_violation USING CONSTRAINT = 'lease_item_cancellation_frozen', MESSAGE = 'Keep the original cancellation and terminal history';
        END IF;
        IF prior_status = 'confirmed' AND NEW.cancelled_at < prior_confirmation_time THEN
            RAISE check_violation USING CONSTRAINT = 'lease_item_cancellation_after_confirmation',
                MESSAGE = 'Cancelling a confirmed line cannot predate its confirmation';
        END IF;
        IF NEW.cancelled_at IS NOT NULL AND EXISTS (
            SELECT 1 FROM public.lifecycle_event WHERE lease_contract_item_id = OLD.lease_contract_item_id AND event_type = 'lease_out'
        ) THEN
            RAISE check_violation USING CONSTRAINT = 'lease_item_used_cancellation', MESSAGE = 'A handed-over rental must be returned';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER lease_item_guard_terms BEFORE INSERT OR UPDATE OR DELETE ON public.lease_contract_item
FOR EACH ROW EXECUTE FUNCTION public.guard_contract_item_terms();

CREATE FUNCTION public.guard_formal_project() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM public.lease_contract WHERE project_id = OLD.project_id AND confirmed_at IS NOT NULL) THEN
        RAISE check_violation USING CONSTRAINT = 'lease_project_formal_terms', MESSAGE = 'Keep the identity, operator and purpose of a project with formal contracts';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER lease_project_guard_terms BEFORE UPDATE OF project_id, operator_org_id, purpose_id ON public.storage_project
FOR EACH ROW WHEN ((OLD.project_id, OLD.operator_org_id, OLD.purpose_id) IS DISTINCT FROM
                   (NEW.project_id, NEW.operator_org_id, NEW.purpose_id))
EXECUTE FUNCTION public.guard_formal_project();

-- Event writes share the contract row with cancellation and closure. Versioning
-- gives repeatable-read writers a stale-write error instead of a stale history.
CREATE FUNCTION public.mark_lease_contract_event_write() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    UPDATE public.lease_contract AS c SET source_ref = c.source_ref
    FROM public.lease_contract_item AS i
    WHERE i.lease_contract_item_id = NEW.lease_contract_item_id AND i.contract_id = c.contract_id;
    RETURN NEW;
END;
$$;

CREATE TRIGGER lease_event_serialize_contract BEFORE INSERT ON public.lifecycle_event
FOR EACH ROW WHEN (NEW.event_type IN ('lease_out','lease_return'))
EXECUTE FUNCTION public.mark_lease_contract_event_write();
