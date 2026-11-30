CREATE TABLE public.data_source (
    source_id text PRIMARY KEY,
    source_name text NOT NULL,
    source_type text NOT NULL,
    publisher text,
    source_url text,
    license text
);

CREATE TABLE public.organization (
    organization_id text PRIMARY KEY,
    name text NOT NULL,
    organization_type text,
    data_origin text NOT NULL CONSTRAINT organization_data_origin_check
        CHECK (data_origin IN ('public_experimental', 'derived_public', 'synthetic'))
);

CREATE TABLE public.battery_unit (
    unit_id text PRIMARY KEY,
    dataset_identifier text UNIQUE,
    external_identifier text,
    identifier_namespace text,
    manufacturer text,
    model text,
    chemistry text,
    nominal_capacity numeric(10,4),
    capacity_unit text,
    nominal_voltage numeric(10,4),
    voltage_unit text,
    physical_source_org_id text REFERENCES public.organization (organization_id),
    current_owner_org_id text REFERENCES public.organization (organization_id),
    registration_status text NOT NULL CONSTRAINT battery_unit_registration_status_check
        CHECK (registration_status IN ('draft', 'registered', 'retired')),
    ownership_status text NOT NULL CONSTRAINT battery_unit_ownership_status_check
        CHECK (ownership_status IN ('verified', 'unknown', 'disputed')),
    identifier_quality text NOT NULL CONSTRAINT battery_unit_identifier_quality_check
        CHECK (identifier_quality IN ('unique', 'duplicate_suspected', 'unresolved')),
    data_origin text NOT NULL CONSTRAINT battery_unit_data_origin_check
        CHECK (data_origin IN ('public_experimental', 'derived_public', 'synthetic')),
    CONSTRAINT battery_unit_registered_owner_check CHECK (
        registration_status <> 'registered'
        OR (current_owner_org_id IS NOT NULL AND ownership_status = 'verified')
    ),
    CONSTRAINT battery_unit_external_identifier_namespace_check
        CHECK (external_identifier IS NULL OR identifier_namespace IS NOT NULL),
    CONSTRAINT battery_unit_verified_owner_check
        CHECK (ownership_status <> 'verified' OR current_owner_org_id IS NOT NULL),
    UNIQUE (identifier_namespace, external_identifier)
);

CREATE TABLE public.battery_unit_source (
    unit_source_id text PRIMARY KEY,
    unit_id text NOT NULL REFERENCES public.battery_unit (unit_id),
    source_id text NOT NULL REFERENCES public.data_source (source_id),
    source_identifier text,
    source_file text NOT NULL,
    source_verification_status text NOT NULL CONSTRAINT battery_unit_source_verification_status_check
        CHECK (source_verification_status IN ('verified', 'unverified', 'unknown')),
    verified_by text,
    evidence_ref text,
    -- The source records store a calendar date for this field.
    verified_at date,
    data_origin text NOT NULL CONSTRAINT battery_unit_source_data_origin_check
        CHECK (data_origin IN ('public_experimental', 'derived_public', 'synthetic')),
    processing_version text,
    screening_status text NOT NULL CONSTRAINT battery_unit_source_screening_status_check
        CHECK (screening_status IN ('passed', 'passed_with_warning')),
    screening_details_json text NOT NULL,
    UNIQUE (unit_id, source_id, source_file)
);

CREATE TABLE public.battery_unit_curve_reference (
    unit_id text PRIMARY KEY REFERENCES public.battery_unit (unit_id),
    reference_battery_id text NOT NULL CONSTRAINT battery_unit_curve_reference_battery_id_check
        CHECK (reference_battery_id ~ '^BATT_0[0-9]{2}$'),
    charge_source_file text NOT NULL,
    charge_curve_ids text NOT NULL,
    discharge_source_file text NOT NULL,
    discharge_curve_ids text NOT NULL,
    data_origin text NOT NULL CONSTRAINT battery_unit_curve_reference_data_origin_check
        CHECK (data_origin = 'synthetic')
);

CREATE TABLE public.chargereferencecurve (
    curve_id text PRIMARY KEY,
    source_cell_ref text NOT NULL,
    run_no bigint NOT NULL CONSTRAINT chargereferencecurve_run_no_check
        CHECK (run_no BETWEEN 1 AND 3),
    source_file text NOT NULL,
    time_column text NOT NULL,
    voltage_column text NOT NULL,
    total_duration_h double precision CONSTRAINT chargereferencecurve_duration_check
        CHECK (total_duration_h > 0),
    UNIQUE (source_cell_ref, run_no)
);

CREATE TABLE public.dischargereferencecurve (
    curve_id text PRIMARY KEY,
    source_cell_ref text NOT NULL,
    run_no bigint NOT NULL CONSTRAINT dischargereferencecurve_run_no_check
        CHECK (run_no BETWEEN 1 AND 3),
    source_file text NOT NULL,
    time_column text NOT NULL,
    voltage_column text NOT NULL,
    total_duration_h double precision CONSTRAINT dischargereferencecurve_duration_check
        CHECK (total_duration_h > 0),
    UNIQUE (source_cell_ref, run_no)
);

CREATE TABLE public.diagnostictest (
    test_id text PRIMARY KEY,
    unit_id text NOT NULL REFERENCES public.battery_unit (unit_id),
    method_version text NOT NULL,
    data_origin text NOT NULL CONSTRAINT diagnostictest_data_origin_check
        CHECK (data_origin = 'synthetic'),
    source_ref text NOT NULL,
    CONSTRAINT ux_part3_diagnostic_test_unit UNIQUE (test_id, unit_id)
);

CREATE TABLE public.testmeasurement (
    test_id text NOT NULL REFERENCES public.diagnostictest (test_id),
    direction text NOT NULL CONSTRAINT testmeasurement_direction_check
        CHECK (direction IN ('charge', 'discharge')),
    point_no bigint NOT NULL CONSTRAINT testmeasurement_point_no_check
        CHECK (point_no BETWEEN 1 AND 3),
    elapsed_time_s double precision NOT NULL CONSTRAINT testmeasurement_elapsed_time_check
        CHECK (elapsed_time_s >= 0),
    voltage_v double precision NOT NULL CONSTRAINT testmeasurement_voltage_check
        CHECK (voltage_v > 0),
    PRIMARY KEY (test_id, direction, point_no)
);

CREATE TABLE public.matchresult (
    test_id text NOT NULL REFERENCES public.diagnostictest (test_id),
    group_no bigint NOT NULL CONSTRAINT matchresult_group_no_check
        CHECK (group_no BETWEEN 1 AND 3),
    charge_curve_id text NOT NULL REFERENCES public.chargereferencecurve (curve_id),
    discharge_curve_id text NOT NULL REFERENCES public.dischargereferencecurve (curve_id),
    charge_start_h double precision NOT NULL,
    charge_end_h double precision NOT NULL,
    discharge_start_h double precision NOT NULL,
    discharge_end_h double precision NOT NULL,
    charge_rmse_v double precision NOT NULL CONSTRAINT matchresult_charge_rmse_check
        CHECK (charge_rmse_v >= 0),
    discharge_rmse_v double precision NOT NULL CONSTRAINT matchresult_discharge_rmse_check
        CHECK (discharge_rmse_v >= 0),
    joint_rmse_v double precision NOT NULL CONSTRAINT matchresult_joint_rmse_check
        CHECK (joint_rmse_v >= 0),
    is_best boolean NOT NULL,
    PRIMARY KEY (test_id, group_no),
    CONSTRAINT matchresult_charge_interval_check
        CHECK (charge_start_h >= 0 AND charge_end_h > charge_start_h),
    CONSTRAINT matchresult_discharge_interval_check
        CHECK (discharge_start_h >= 0 AND discharge_end_h > discharge_start_h)
);

CREATE TABLE public.use_purpose (
    purpose_id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY
        CONSTRAINT use_purpose_id_check CHECK (purpose_id BETWEEN 1 AND 10),
    purpose_code text NOT NULL UNIQUE CONSTRAINT use_purpose_code_check
        CHECK (purpose_code = 'P' || lpad(purpose_id::text, 2, '0')),
    purpose_name text NOT NULL UNIQUE CONSTRAINT use_purpose_name_check
        CHECK (btrim(purpose_name) <> ''),
    scenario_desc text NOT NULL CONSTRAINT use_purpose_scenario_desc_check
        CHECK (btrim(scenario_desc) <> ''),
    priority_no bigint UNIQUE,
    is_fallback boolean NOT NULL,
    is_active boolean NOT NULL,
    CONSTRAINT use_purpose_fallback_priority_check CHECK (
        (purpose_id = 10 AND is_fallback AND priority_no IS NULL)
        OR (purpose_id BETWEEN 1 AND 9 AND NOT is_fallback AND priority_no IS NOT NULL AND priority_no > 0)
    )
);

CREATE TABLE public.purpose_criterion (
    criterion_id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    purpose_id bigint NOT NULL REFERENCES public.use_purpose (purpose_id)
        CONSTRAINT purpose_criterion_purpose_id_check CHECK (purpose_id BETWEEN 1 AND 9),
    metric_name text NOT NULL CONSTRAINT purpose_criterion_metric_name_check CHECK (metric_name IN (
        'nominal_capacity', 'match_confidence',
        'charge_position_ratio', 'discharge_position_ratio',
        'charge_avg_voltage', 'discharge_avg_voltage',
        'charge_voltage_span', 'discharge_voltage_span', 'sim_health_index'
    )),
    operator text NOT NULL CONSTRAINT purpose_criterion_operator_check
        CHECK (operator IN ('≥', '≤', 'between')),
    threshold_min double precision NOT NULL,
    threshold_max double precision,
    unit text NOT NULL CONSTRAINT purpose_criterion_unit_check
        CHECK (btrim(unit) <> ''),
    weight double precision NOT NULL CONSTRAINT purpose_criterion_weight_check
        CHECK (weight > 0 AND weight <= 1),
    is_required boolean NOT NULL,
    rule_version text NOT NULL CONSTRAINT purpose_criterion_rule_version_check
        CHECK (btrim(rule_version) <> ''),
    CONSTRAINT purpose_criterion_threshold_range_check CHECK (
        (operator = 'between' AND threshold_max IS NOT NULL AND threshold_min <= threshold_max)
        OR (operator IN ('≥', '≤') AND threshold_max IS NULL)
    )
);

CREATE TABLE public.eligibility_assessment (
    assessment_id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    unit_id text NOT NULL REFERENCES public.battery_unit (unit_id),
    test_id text NOT NULL,
    group_no bigint NOT NULL,
    assessment_time timestamptz NOT NULL,
    rule_version text NOT NULL CONSTRAINT eligibility_assessment_rule_version_check
        CHECK (btrim(rule_version) <> ''),
    status text NOT NULL CONSTRAINT eligibility_assessment_status_check
        CHECK (status IN ('draft', 'final', 'need_retest')),
    final_purpose_id bigint REFERENCES public.use_purpose (purpose_id),
    final_score double precision CONSTRAINT eligibility_assessment_final_score_check
        CHECK (final_score BETWEEN 0 AND 100),
    remark text,
    data_origin text NOT NULL CONSTRAINT eligibility_assessment_data_origin_check
        CHECK (data_origin IN ('public_experimental', 'derived_public', 'synthetic')),
    FOREIGN KEY (test_id, group_no) REFERENCES public.matchresult (test_id, group_no),
    FOREIGN KEY (test_id, unit_id) REFERENCES public.diagnostictest (test_id, unit_id),
    CONSTRAINT eligibility_assessment_final_result_check CHECK (
        (status IN ('draft', 'need_retest') AND final_purpose_id IS NULL AND final_score IS NULL)
        OR (status = 'final' AND final_purpose_id IS NOT NULL AND (
            (final_purpose_id = 10 AND final_score IS NULL)
            OR (final_purpose_id BETWEEN 1 AND 9 AND final_score IS NOT NULL)
        ))
    )
);

CREATE TABLE public.assessment_metric (
    metric_id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    assessment_id bigint NOT NULL REFERENCES public.eligibility_assessment (assessment_id),
    metric_name text NOT NULL CONSTRAINT assessment_metric_name_check CHECK (metric_name IN (
        'nominal_capacity', 'match_confidence',
        'charge_position_ratio', 'discharge_position_ratio',
        'charge_avg_voltage', 'discharge_avg_voltage',
        'charge_voltage_span', 'discharge_voltage_span', 'sim_health_index'
    )),
    metric_value double precision NOT NULL CONSTRAINT assessment_metric_value_check
        CHECK (metric_value >= 0),
    unit text NOT NULL CONSTRAINT assessment_metric_unit_check
        CHECK (btrim(unit) <> ''),
    source_type text NOT NULL CONSTRAINT assessment_metric_source_type_check
        CHECK (source_type IN ('UNIT', 'TEST', 'MATCH', 'DERIVED')),
    source_ref text NOT NULL CONSTRAINT assessment_metric_source_ref_check
        CHECK (btrim(source_ref) <> ''),
    calculation_method text,
    UNIQUE (assessment_id, metric_name),
    CONSTRAINT assessment_metric_ratio_value_check CHECK (
        metric_name NOT IN (
            'match_confidence', 'charge_position_ratio',
            'discharge_position_ratio', 'sim_health_index'
        ) OR metric_value BETWEEN 0 AND 1
    )
);

CREATE TABLE public.purpose_evaluation (
    assessment_id bigint NOT NULL REFERENCES public.eligibility_assessment (assessment_id),
    purpose_id bigint NOT NULL REFERENCES public.use_purpose (purpose_id)
        CONSTRAINT purpose_evaluation_purpose_id_check CHECK (purpose_id BETWEEN 1 AND 9),
    score double precision NOT NULL CONSTRAINT purpose_evaluation_score_check
        CHECK (score BETWEEN 0 AND 100),
    is_eligible boolean NOT NULL,
    rank_no bigint,
    fail_reason text,
    PRIMARY KEY (assessment_id, purpose_id),
    UNIQUE (assessment_id, rank_no),
    CONSTRAINT purpose_evaluation_result_check CHECK (
        (is_eligible AND rank_no IS NOT NULL AND rank_no BETWEEN 1 AND 9 AND fail_reason IS NULL)
        OR (NOT is_eligible AND score = 0 AND rank_no IS NULL AND fail_reason IS NOT NULL AND btrim(fail_reason) <> '')
    )
);

CREATE TABLE public.lifecycle_event (
    event_id text PRIMARY KEY,
    battery_unit_id text REFERENCES public.battery_unit (unit_id),
    battery_pack_id text,
    actor_org_id text REFERENCES public.organization (organization_id),
    from_owner_org_id text REFERENCES public.organization (organization_id),
    to_owner_org_id text REFERENCES public.organization (organization_id),
    lease_contract_item_id text,
    event_type text NOT NULL,
    occurred_at timestamptz,
    recorded_at timestamptz NOT NULL,
    evidence_ref text,
    data_origin text NOT NULL CONSTRAINT lifecycle_event_data_origin_check
        CHECK (data_origin IN ('public_experimental', 'derived_public', 'synthetic')),
    CONSTRAINT lifecycle_event_asset_target_check CHECK (
        (battery_unit_id IS NOT NULL AND battery_pack_id IS NULL)
        OR (battery_unit_id IS NULL AND battery_pack_id IS NOT NULL)
    ),
    CONSTRAINT lifecycle_event_ownership_transfer_check CHECK (
        event_type <> 'ownership_transfer'
        OR (from_owner_org_id IS NOT NULL AND to_owner_org_id IS NOT NULL
            AND occurred_at IS NOT NULL AND evidence_ref IS NOT NULL)
    )
);
