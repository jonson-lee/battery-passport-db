-- Trace a unit's assessment and composition history, and read its events in timeline order.
CREATE INDEX eligibility_assessment_unit_latest_idx
    ON public.eligibility_assessment (unit_id, assessment_time DESC, assessment_id DESC);

CREATE INDEX battery_pack_unit_unit_history_idx
    ON public.battery_pack_unit (unit_id, joined_at, pack_unit_id);

CREATE INDEX lifecycle_event_unit_timeline_idx
    ON public.lifecycle_event (battery_unit_id, (coalesce(occurred_at, recorded_at)), recorded_at, event_id)
    WHERE battery_unit_id IS NOT NULL;

-- Match the ordering and tie-breaker used to select a pack's latest release.
CREATE INDEX service_release_pack_latest_idx
    ON public.service_release (pack_id, decided_at DESC, release_code COLLATE "C" DESC);

-- Cover noncancelled due-date searches and the reservation trigger's half-open overlap check.
CREATE INDEX lease_contract_item_due_idx
    ON public.lease_contract_item (planned_end_at)
    WHERE cancelled_at IS NULL;

CREATE INDEX lease_contract_item_pack_interval_idx
    ON public.lease_contract_item (pack_id, planned_start_at, planned_end_at)
    WHERE cancelled_at IS NULL;
