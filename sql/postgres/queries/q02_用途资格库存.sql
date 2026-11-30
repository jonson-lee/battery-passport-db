-- Change purpose_code to select a use from P01–P09. P10 is the recycling fallback.
-- Count all units once, including installed units. Use the latest assessment
-- and its result for this purpose. Missing, draft and retest results remain pending.
WITH parameters AS (
    SELECT 'P04'::text AS purpose_code
), selected_purpose AS (
    SELECT p.purpose_id, p.purpose_code, p.purpose_name
    FROM public.use_purpose AS p
    JOIN parameters AS input ON input.purpose_code = p.purpose_code
    WHERE NOT p.is_fallback
), latest_assessment AS (
    SELECT DISTINCT ON (a.unit_id) a.unit_id, a.assessment_id, a.status
    FROM public.eligibility_assessment AS a
    ORDER BY a.unit_id, a.assessment_time DESC, a.assessment_id DESC
), classified_units AS (
    SELECT CASE
        WHEN result.is_eligible IS TRUE THEN 'eligible'
        WHEN result.is_eligible IS FALSE THEN 'rejected'
        ELSE 'pending_review'
    END AS eligibility_status
    FROM selected_purpose AS purpose
    CROSS JOIN public.battery_unit AS unit
    LEFT JOIN latest_assessment AS assessment ON assessment.unit_id = unit.unit_id
    LEFT JOIN public.purpose_evaluation AS result
        ON result.assessment_id = assessment.assessment_id
        AND result.purpose_id = purpose.purpose_id
        AND assessment.status = 'final'
), statuses (status_order, eligibility_status) AS (
    VALUES (1, 'eligible'), (2, 'rejected'), (3, 'pending_review')
)
SELECT
    purpose.purpose_code,
    purpose.purpose_name,
    statuses.eligibility_status,
    count(classified_units.eligibility_status) AS unit_count
FROM selected_purpose AS purpose
CROSS JOIN statuses
LEFT JOIN classified_units ON classified_units.eligibility_status = statuses.eligibility_status
GROUP BY purpose.purpose_code, purpose.purpose_name, statuses.status_order, statuses.eligibility_status
ORDER BY statuses.status_order;
