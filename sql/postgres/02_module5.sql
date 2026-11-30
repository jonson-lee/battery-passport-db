CREATE TABLE public.storage_project (
    project_id text PRIMARY KEY CHECK (btrim(project_id) <> ''),
    project_name text NOT NULL CHECK (btrim(project_name) <> ''),
    site_description text,
    operator_org_id text NOT NULL REFERENCES public.organization (organization_id),
    purpose_id bigint NOT NULL REFERENCES public.use_purpose (purpose_id),
    data_origin text NOT NULL CHECK (data_origin = 'synthetic'),
    recorded_at timestamptz NOT NULL,
    source_ref text NOT NULL CHECK (btrim(source_ref) <> '')
);

CREATE TABLE public.lease_contract (
    contract_id text PRIMARY KEY CHECK (btrim(contract_id) <> ''),
    contract_no text NOT NULL UNIQUE CHECK (btrim(contract_no) <> ''),
    project_id text NOT NULL REFERENCES public.storage_project (project_id),
    lessor_org_id text NOT NULL REFERENCES public.organization (organization_id),
    lessee_org_id text NOT NULL REFERENCES public.organization (organization_id),
    status text NOT NULL CHECK (status IN ('draft', 'confirmed', 'closed', 'cancelled')),
    confirmed_at timestamptz,
    closed_at timestamptz,
    cancelled_at timestamptz,
    cancel_reason text,
    data_origin text NOT NULL CHECK (data_origin = 'synthetic'),
    recorded_at timestamptz NOT NULL,
    source_ref text NOT NULL CHECK (btrim(source_ref) <> ''),
    CONSTRAINT lease_contract_confirmed_at_order_check
        CHECK (confirmed_at IS NULL OR confirmed_at >= recorded_at),
    CONSTRAINT lease_contract_closed_at_order_check
        CHECK (closed_at IS NULL OR (confirmed_at IS NOT NULL AND closed_at >= confirmed_at)),
    CONSTRAINT lease_contract_cancelled_at_order_check
        CHECK (cancelled_at IS NULL OR cancelled_at >= COALESCE(confirmed_at, recorded_at)),
    CONSTRAINT lease_contract_status_dates_check CHECK (
        (status = 'draft' AND confirmed_at IS NULL AND closed_at IS NULL
            AND cancelled_at IS NULL AND cancel_reason IS NULL)
        OR (status = 'confirmed' AND confirmed_at IS NOT NULL AND closed_at IS NULL
            AND cancelled_at IS NULL AND cancel_reason IS NULL)
        OR (status = 'closed' AND confirmed_at IS NOT NULL AND closed_at IS NOT NULL
            AND cancelled_at IS NULL AND cancel_reason IS NULL)
        OR (status = 'cancelled' AND closed_at IS NULL AND cancelled_at IS NOT NULL
            AND btrim(COALESCE(cancel_reason, '')) <> '')
    )
);

CREATE TABLE public.lease_contract_item (
    lease_contract_item_id text PRIMARY KEY CHECK (btrim(lease_contract_item_id) <> ''),
    contract_id text NOT NULL REFERENCES public.lease_contract (contract_id),
    pack_id text NOT NULL REFERENCES public.battery_pack (pack_id),
    line_no bigint NOT NULL CHECK (line_no > 0),
    planned_start_at timestamptz NOT NULL,
    planned_end_at timestamptz NOT NULL,
    cancelled_at timestamptz,
    cancel_reason text,
    data_origin text NOT NULL CHECK (data_origin = 'synthetic'),
    recorded_at timestamptz NOT NULL,
    source_ref text NOT NULL CHECK (btrim(source_ref) <> ''),
    UNIQUE (contract_id, line_no),
    CONSTRAINT lease_contract_item_planned_interval_check
        CHECK (planned_start_at < planned_end_at)
);

CREATE TABLE public.lease_event_detail (
    event_id text PRIMARY KEY REFERENCES public.lifecycle_event (event_id)
        DEFERRABLE INITIALLY DEFERRED,
    release_code text REFERENCES public.service_release (release_code),
    recorded_by text NOT NULL CHECK (btrim(recorded_by) <> ''),
    notes text,
    supersedes_event_id text UNIQUE REFERENCES public.lease_event_detail (event_id),
    CONSTRAINT lease_event_detail_distinct_event_check
        CHECK (supersedes_event_id IS NULL OR supersedes_event_id <> event_id),
    CONSTRAINT lease_event_detail_correction_notes_check
        CHECK (supersedes_event_id IS NULL OR btrim(COALESCE(notes, '')) <> '')
);

CREATE FUNCTION public.validate_lease_contract_reservations(affected_contract_id text)
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    affected_pack_id text;
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM public.lease_contract
        WHERE contract_id = affected_contract_id AND status = 'confirmed'
    ) THEN
        RETURN;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM public.lease_contract_item
        WHERE contract_id = affected_contract_id AND cancelled_at IS NULL
    ) THEN
        RAISE check_violation USING
            CONSTRAINT = 'lease_contract_with_uncancelled_item',
            MESSAGE = format('Confirmed contract %s requires an uncancelled item', affected_contract_id);
    END IF;

    -- Competing bookings write the same pack row before checking for conflicts.
    -- The row version also detects conflicts under repeatable-read snapshots.
    FOR affected_pack_id IN
        SELECT DISTINCT pack_id FROM public.lease_contract_item
        WHERE contract_id = affected_contract_id AND cancelled_at IS NULL
        ORDER BY pack_id
    LOOP
        UPDATE public.battery_pack
        SET source_ref = source_ref
        WHERE pack_id = affected_pack_id;
    END LOOP;

    IF EXISTS (
        SELECT 1
        FROM public.lease_contract_item AS item
        JOIN public.lease_contract_item AS competing_item
          ON competing_item.pack_id = item.pack_id
         AND competing_item.lease_contract_item_id <> item.lease_contract_item_id
         AND competing_item.cancelled_at IS NULL
         AND competing_item.planned_start_at < item.planned_end_at
         AND item.planned_start_at < competing_item.planned_end_at
        JOIN public.lease_contract AS competing_contract
          ON competing_contract.contract_id = competing_item.contract_id
         AND competing_contract.status = 'confirmed'
        WHERE item.contract_id = affected_contract_id AND item.cancelled_at IS NULL
    ) THEN
        RAISE exclusion_violation USING
            CONSTRAINT = 'lease_contract_reservation_no_overlap',
            MESSAGE = format('Contract %s overlaps a confirmed reservation for the same pack', affected_contract_id);
    END IF;
END;
$$;

CREATE FUNCTION public.check_lease_contract_reservations()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM public.validate_lease_contract_reservations(NEW.contract_id);
    RETURN NULL;
END;
$$;

CREATE FUNCTION public.check_lease_contract_item_reservations()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    affected_contract_ids text[];
    affected_contract_id text;
BEGIN
    CASE TG_OP
        WHEN 'INSERT' THEN affected_contract_ids := ARRAY[NEW.contract_id];
        WHEN 'DELETE' THEN affected_contract_ids := ARRAY[OLD.contract_id];
        ELSE affected_contract_ids := ARRAY[OLD.contract_id, NEW.contract_id];
    END CASE;

    FOR affected_contract_id IN SELECT DISTINCT unnest(affected_contract_ids) ORDER BY 1 LOOP
        -- Serialize item changes with confirmation and with other item changes.
        UPDATE public.lease_contract
        SET source_ref = source_ref
        WHERE contract_id = affected_contract_id;

        PERFORM public.validate_lease_contract_reservations(affected_contract_id);
    END LOOP;
    RETURN NULL;
END;
$$;

-- Check transaction-end state so a contract and its items can be loaded together.
CREATE CONSTRAINT TRIGGER lease_contract_reservations_check
AFTER INSERT OR UPDATE OF contract_id, status ON public.lease_contract
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION public.check_lease_contract_reservations();

CREATE CONSTRAINT TRIGGER lease_contract_item_reservations_check
AFTER INSERT OR DELETE OR UPDATE OF contract_id, pack_id, planned_start_at, planned_end_at, cancelled_at
ON public.lease_contract_item
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION public.check_lease_contract_item_reservations();
