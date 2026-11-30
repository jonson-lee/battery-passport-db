-- Opt-in step for a dedicated database after rebuild. Run as the schema administrator
-- with CREATEROLE and the ability to grant privileges on these objects.
-- Membership in these NOLOGIN groups is assigned separately by the administrator.
BEGIN;

DO $$
DECLARE
    group_name text;
    existing_role record;
BEGIN
    FOREACH group_name IN ARRAY ARRAY['iba6151_owner', 'iba6151_app', 'iba6151_readonly'] LOOP
        SELECT * INTO existing_role FROM pg_catalog.pg_roles WHERE rolname = group_name;
        IF NOT FOUND THEN
            EXECUTE format('CREATE ROLE %I NOLOGIN', group_name);
        ELSIF existing_role.rolcanlogin OR existing_role.rolsuper OR existing_role.rolcreaterole
           OR existing_role.rolcreatedb OR existing_role.rolreplication OR existing_role.rolbypassrls
           OR EXISTS (SELECT 1 FROM pg_catalog.pg_auth_members WHERE member = existing_role.oid)
        THEN
            RAISE EXCEPTION 'Role % conflicts with the project permission groups', group_name;
        END IF;
    END LOOP;
END;
$$;

REVOKE CREATE ON SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION
    public.guard_contract_terms(),
    public.guard_contract_item_terms(),
    public.guard_formal_project(),
    public.mark_lease_contract_event_write(),
    public.check_contract_completion(text, timestamptz),
    public.pack_actual_occupancy(text),
    public.validate_occupied_pack(text),
    public.guard_occupied_pack_owner(),
    public.guard_occupied_pack_member(),
    public.check_lease_fact_occupied_pack(),
    public.set_release_inspection_composition(),
    public.queue_linked_release_checks(),
    public.check_release_inspection_evidence(),
    public.validate_release_evidence(text),
    public.reject_lease_history_change(),
    public.check_lease_event_booking_open(),
    public.validate_lease_event_pair(),
    public.check_lease_event_pair(text, boolean),
    public.check_actual_lease_periods(text),
    public.check_handover_evidence(text, bigint, text, timestamptz, text),
    public.validate_lease_contract_reservations(text),
    public.check_lease_contract_reservations(),
    public.check_lease_contract_item_reservations()
    FROM PUBLIC;

-- Administrative grants leave existing objects owned by the role that built the schema.
-- ALTER/DROP of those objects still requires the actual owner or a superuser.
GRANT ALL ON SCHEMA public TO iba6151_owner;
GRANT ALL ON ALL TABLES IN SCHEMA public TO iba6151_owner;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO iba6151_owner;
GRANT EXECUTE ON FUNCTION
    public.guard_contract_terms(),
    public.guard_contract_item_terms(),
    public.guard_formal_project(),
    public.mark_lease_contract_event_write(),
    public.check_contract_completion(text, timestamptz),
    public.pack_actual_occupancy(text),
    public.validate_occupied_pack(text),
    public.guard_occupied_pack_owner(),
    public.guard_occupied_pack_member(),
    public.check_lease_fact_occupied_pack(),
    public.set_release_inspection_composition(),
    public.queue_linked_release_checks(),
    public.check_release_inspection_evidence(),
    public.validate_release_evidence(text),
    public.reject_lease_history_change(),
    public.check_lease_event_booking_open(),
    public.validate_lease_event_pair(),
    public.check_lease_event_pair(text, boolean),
    public.check_actual_lease_periods(text),
    public.check_handover_evidence(text, bigint, text, timestamptz, text),
    public.validate_lease_contract_reservations(text),
    public.check_lease_contract_reservations(),
    public.check_lease_contract_item_reservations()
    TO iba6151_owner;

GRANT USAGE ON SCHEMA public TO iba6151_app, iba6151_readonly;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO iba6151_app, iba6151_readonly;

-- The leasing application edits projects, contracts and items, and appends event history.
GRANT INSERT, UPDATE, DELETE ON
    public.storage_project, public.lease_contract, public.lease_contract_item TO iba6151_app;
GRANT INSERT ON public.lifecycle_event, public.lease_event_detail TO iba6151_app;

-- Reservation validation updates pack and contract row versions to serialize writers.
GRANT UPDATE (source_ref) ON public.battery_pack TO iba6151_app;
GRANT EXECUTE ON FUNCTION
    public.check_contract_completion(text, timestamptz),
    public.pack_actual_occupancy(text),
    public.validate_occupied_pack(text),
    public.validate_lease_contract_reservations(text),
    public.check_lease_event_pair(text, boolean),
    public.check_actual_lease_periods(text),
    public.check_handover_evidence(text, bigint, text, timestamptz, text)
    TO iba6151_app;

COMMIT;
