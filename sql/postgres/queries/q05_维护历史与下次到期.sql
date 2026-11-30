-- Edit pack_code to focus on one pack. NULL shows all packs with maintenance history.
-- The demo interval starts at the latest completed periodic service's occurrence time.
-- The source records maintenance occurrences and outcomes only.
WITH parameters AS (
    SELECT NULL::text AS pack_code,
           timestamptz '2026-11-22 12:00:00+08:00' AS as_of,
           30 AS demo_service_interval_days
), maintenance_history AS (
    SELECT
        pack.pack_code,
        pack.business_status AS pack_status,
        maintenance.maintenance_id,
        maintenance.maintenance_type,
        coalesce(maintenance.execution_result, 'in_progress') AS execution_status,
        event.occurred_at,
        event.recorded_at,
        actor.name AS actor_name,
        maintenance.problem_summary,
        maintenance.action_summary,
        event.evidence_ref,
        event.data_origin,
        max(event.occurred_at) FILTER (
            WHERE maintenance.maintenance_type = 'periodic_service'
              AND maintenance.execution_result = 'completed'
        ) OVER (PARTITION BY pack.pack_id) AS last_completed_periodic_service_at,
        parameters.demo_service_interval_days,
        parameters.as_of
    FROM public.maintenance_event AS maintenance
    JOIN public.lifecycle_event AS event ON event.event_id = maintenance.maintenance_id
    JOIN public.battery_pack AS pack ON pack.pack_id = event.battery_pack_id
    LEFT JOIN public.organization AS actor ON actor.organization_id = event.actor_org_id
    CROSS JOIN parameters
    WHERE event.event_type = 'maintenance'
      AND (parameters.pack_code IS NULL OR pack.pack_code = parameters.pack_code)
      AND event.recorded_at <= parameters.as_of
      AND (event.occurred_at IS NULL OR event.occurred_at <= parameters.as_of)
)
SELECT
    maintenance_history.*,
    (
        (last_completed_periodic_service_at AT TIME ZONE 'Asia/Shanghai')
        + make_interval(days => demo_service_interval_days)
    ) AT TIME ZONE 'Asia/Shanghai' AS demo_next_due_at
FROM maintenance_history
ORDER BY pack_code, occurred_at DESC NULLS LAST, recorded_at DESC, maintenance_id;
