-- Edit the serial number and its namespace to select another cell.
-- For ordering only, use recorded_at when occurred_at is unavailable.
WITH parameters AS (
    SELECT 'section1-sim-v1:battery-serial'::text AS identifier_namespace,
           'SIM-SN-000012'::text AS serial_number
), events AS (
    SELECT
        unit.external_identifier AS serial_number,
        unit.unit_id,
        event.event_id,
        event.event_type,
        event.occurred_at,
        event.recorded_at,
        coalesce(event.occurred_at, event.recorded_at) AS timeline_at,
        event.actor_org_id,
        event.from_owner_org_id,
        event.to_owner_org_id,
        event.evidence_ref,
        event.data_origin
    FROM public.battery_unit AS unit
    JOIN parameters ON parameters.identifier_namespace = unit.identifier_namespace
                   AND parameters.serial_number = unit.external_identifier
    JOIN public.lifecycle_event AS event ON event.battery_unit_id = unit.unit_id
)
SELECT
    events.serial_number,
    events.unit_id,
    row_number() OVER timeline AS event_no,
    events.event_id,
    events.event_type,
    events.occurred_at,
    events.recorded_at,
    events.timeline_at,
    lag(events.event_type) OVER timeline AS previous_event_type,
    events.timeline_at - lag(events.timeline_at) OVER timeline AS elapsed_since_previous,
    actor.name AS actor_name,
    previous_owner.name AS from_owner_name,
    next_owner.name AS to_owner_name,
    events.evidence_ref,
    events.data_origin
FROM events
LEFT JOIN public.organization AS actor ON actor.organization_id = events.actor_org_id
LEFT JOIN public.organization AS previous_owner ON previous_owner.organization_id = events.from_owner_org_id
LEFT JOIN public.organization AS next_owner ON next_owner.organization_id = events.to_owner_org_id
WINDOW timeline AS (
    PARTITION BY events.unit_id
    ORDER BY events.timeline_at, events.recorded_at, events.event_id
)
ORDER BY event_no;
