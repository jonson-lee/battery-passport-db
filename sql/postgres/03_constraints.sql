-- Cross-module references that can only be declared after all tables exist.
ALTER TABLE public.lease_contract_item
    ADD CONSTRAINT lease_contract_item_pack_key UNIQUE (lease_contract_item_id, pack_id);

ALTER TABLE public.lifecycle_event
    ADD CONSTRAINT lifecycle_event_pack_fk
        FOREIGN KEY (battery_pack_id) REFERENCES public.battery_pack (pack_id),
    ADD CONSTRAINT lifecycle_event_lease_item_pack_fk
        FOREIGN KEY (lease_contract_item_id, battery_pack_id)
        REFERENCES public.lease_contract_item (lease_contract_item_id, pack_id),
    ADD CONSTRAINT lifecycle_event_lease_target_check CHECK (
        (lease_contract_item_id IS NULL OR battery_pack_id IS NOT NULL)
        AND (event_type NOT IN ('lease_out', 'lease_return') OR lease_contract_item_id IS NOT NULL)
    );
