-- Fill the shared key from the release so callers only supply the two business identifiers.
-- Both foreign keys then guard the link and subsequent updates to either parent.
CREATE OR REPLACE FUNCTION public.set_release_inspection_composition() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    SELECT r.pack_id, r.composition_as_of
    INTO NEW.pack_id, NEW.composition_as_of
    FROM public.service_release AS r
    WHERE r.release_code = NEW.release_code;

    IF NOT FOUND THEN
        RAISE foreign_key_violation USING
            MESSAGE = 'Inspection evidence must reference an existing service release',
            CONSTRAINT = 'service_release_inspection_release_fkey';
    END IF;
    -- A simultaneous inspection edit must see this new link when it queues
    -- release checks. Touch its row version to serialize the two writers.
    UPDATE public.pack_inspection SET source_ref = source_ref
    WHERE inspection_code = NEW.inspection_code;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE TRIGGER service_release_inspection_set_composition
BEFORE INSERT OR UPDATE ON public.service_release_inspection
FOR EACH ROW EXECUTE FUNCTION public.set_release_inspection_composition();

-- A maintenance child requires a pack-targeted maintenance event with an actor.
-- The conditional key protects the child when a previously valid parent changes.
ALTER TABLE public.lifecycle_event
    ADD COLUMN maintenance_parent_id text GENERATED ALWAYS AS (
        CASE WHEN event_type = 'maintenance' AND battery_pack_id IS NOT NULL
                  AND actor_org_id IS NOT NULL THEN event_id END
    ) STORED UNIQUE,
    ADD CONSTRAINT lifecycle_event_id_pack_key UNIQUE (event_id, battery_pack_id);

ALTER TABLE public.maintenance_event
    DROP CONSTRAINT maintenance_event_maintenance_id_fkey,
    ADD CONSTRAINT maintenance_event_typed_parent_fk FOREIGN KEY (maintenance_id)
        REFERENCES public.lifecycle_event (maintenance_parent_id);

-- The original maintenance FK identifies the subtype. These pairs also require
-- its parent's pack to match on both source assignment and later parent edits.
ALTER TABLE public.assembly_job
    ADD CONSTRAINT assembly_job_id_pack_key UNIQUE (job_code, pack_id),
    ADD CONSTRAINT assembly_job_maintenance_pack_fk FOREIGN KEY (maintenance_id, pack_id)
        REFERENCES public.lifecycle_event (event_id, battery_pack_id);

ALTER TABLE public.battery_pack_unit
    ADD CONSTRAINT pack_unit_add_source_check CHECK (
        num_nonnulls(added_by_job_code, added_by_maintenance_id) = 1 OR
        (added_by_job_code IS NULL AND added_by_maintenance_id IS NULL AND source_missing_reason IS NOT NULL)
    ),
    ADD CONSTRAINT pack_unit_remove_source_check CHECK (
        removed_at IS NULL OR num_nonnulls(removed_by_job_code, removed_by_maintenance_id) = 1 OR
        (removed_by_job_code IS NULL AND removed_by_maintenance_id IS NULL AND source_missing_reason IS NOT NULL)
    ),
    ADD CONSTRAINT pack_unit_add_job_pack_fk FOREIGN KEY (added_by_job_code, pack_id)
        REFERENCES public.assembly_job (job_code, pack_id),
    ADD CONSTRAINT pack_unit_add_maintenance_pack_fk FOREIGN KEY (added_by_maintenance_id, pack_id)
        REFERENCES public.lifecycle_event (event_id, battery_pack_id),
    ADD CONSTRAINT pack_unit_remove_job_pack_fk FOREIGN KEY (removed_by_job_code, pack_id)
        REFERENCES public.assembly_job (job_code, pack_id),
    ADD CONSTRAINT pack_unit_remove_maintenance_pack_fk FOREIGN KEY (removed_by_maintenance_id, pack_id)
        REFERENCES public.lifecycle_event (event_id, battery_pack_id);

ALTER TABLE public.pack_inspection
    ADD CONSTRAINT pack_inspection_job_pack_fk FOREIGN KEY (triggered_by_job_code, pack_id)
        REFERENCES public.assembly_job (job_code, pack_id),
    ADD CONSTRAINT pack_inspection_maintenance_pack_fk FOREIGN KEY (triggered_by_maintenance_id, pack_id)
        REFERENCES public.lifecycle_event (event_id, battery_pack_id);

-- Serialize changes to the set of evidence for each decision, including edits
-- to the result or time of an inspection already used by multiple decisions.
-- An actual row version (even with an unchanged value) also detects stale
-- repeatable-read writers. The business assertion runs on transaction-end state.
CREATE FUNCTION public.queue_linked_release_checks() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    affected_code text;
BEGIN
    IF TG_TABLE_NAME = 'pack_inspection' THEN
        FOR affected_code IN
            SELECT e.release_code FROM public.service_release_inspection AS e
            WHERE e.inspection_code = NEW.inspection_code ORDER BY e.release_code
        LOOP
            UPDATE public.service_release SET source_ref = source_ref WHERE release_code = affected_code;
        END LOOP;
    ELSE
        FOR affected_code IN
            SELECT DISTINCT code FROM unnest(ARRAY[
                CASE WHEN TG_OP <> 'INSERT' THEN OLD.release_code END,
                CASE WHEN TG_OP <> 'DELETE' THEN NEW.release_code END
            ]) AS rows(code) WHERE code IS NOT NULL ORDER BY code
        LOOP
            UPDATE public.service_release SET source_ref = source_ref WHERE release_code = affected_code;
        END LOOP;
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER service_release_inspection_queue_check
AFTER INSERT OR UPDATE OR DELETE ON public.service_release_inspection
FOR EACH ROW EXECUTE FUNCTION public.queue_linked_release_checks();

CREATE TRIGGER pack_inspection_queue_release_checks
AFTER UPDATE OF inspection_result, inspected_at, composition_order ON public.pack_inspection
FOR EACH ROW WHEN ((OLD.inspection_result, OLD.inspected_at, OLD.composition_order)
                   IS DISTINCT FROM (NEW.inspection_result, NEW.inspected_at, NEW.composition_order))
EXECUTE FUNCTION public.queue_linked_release_checks();

CREATE FUNCTION public.validate_release_evidence(target_release_code text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    decision public.service_release%ROWTYPE;
    wrong_order boolean;
    later_inspection boolean;
    passing_inspection boolean;
BEGIN
    SELECT * INTO decision FROM public.service_release WHERE release_code = target_release_code;
    IF NOT FOUND THEN
        RETURN;
    END IF;
    SELECT bool_or(i.composition_order IS DISTINCT FROM decision.composition_order),
           bool_or(i.inspected_at > decision.decided_at),
           bool_or(i.inspection_result IN ('pass', 'pass_with_observation'))
    INTO wrong_order, later_inspection, passing_inspection
    FROM public.service_release_inspection AS link
    JOIN public.pack_inspection AS i USING (inspection_code)
    WHERE link.release_code = decision.release_code;

    IF wrong_order THEN
        RAISE check_violation USING CONSTRAINT = 'release_evidence_composition_order',
            MESSAGE = format('Evidence and release %s require the same composition order', decision.release_code);
    END IF;
    IF later_inspection THEN
        RAISE check_violation USING CONSTRAINT = 'release_evidence_inspection_time',
            MESSAGE = format('Inspection evidence must exist by the decision time of %s', decision.release_code);
    END IF;
    IF decision.decision_result = 'allowed' AND NOT coalesce(passing_inspection, false) THEN
        RAISE check_violation USING CONSTRAINT = 'allowed_release_requires_passing_inspection',
            MESSAGE = format('Allowed release %s requires a passing inspection', decision.release_code);
    END IF;
END;
$$;

CREATE FUNCTION public.check_release_inspection_evidence() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM public.validate_release_evidence(NEW.release_code);
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER service_release_evidence_check
AFTER INSERT OR UPDATE ON public.service_release
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION public.check_release_inspection_evidence();
