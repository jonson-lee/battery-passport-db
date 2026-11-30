-- Outstanding handovers known at snapshot_at, including overdue items. Edit either parameter.
WITH parameters AS (
    SELECT public.demo_snapshot_at() AS snapshot_at, interval '30 days' AS due_window
)
SELECT
    contract.contract_no,
    state.line_no,
    pack.pack_code,
    project.project_name,
    state.snapshot_at,
    state.actual_handover_at,
    state.planned_end_at,
    state.planned_end_at - state.snapshot_at AS time_to_due,
    CASE
        WHEN state.overdue = 1 THEN 'overdue'
        WHEN state.planned_end_at <= state.snapshot_at + parameters.due_window THEN 'due_within_window'
        ELSE 'due_later'
    END AS due_status
FROM parameters
CROSS JOIN LATERAL public.lease_item_state_as_of(parameters.snapshot_at) AS state
JOIN public.lease_contract AS contract ON contract.contract_id = state.contract_id
JOIN public.battery_pack AS pack ON pack.pack_id = state.pack_id
JOIN public.storage_project AS project ON project.project_id = state.project_id
WHERE state.cancelled_at IS NULL AND state.item_status = 'on_lease'
ORDER BY state.planned_end_at, pack.pack_code, contract.contract_no, state.line_no;
