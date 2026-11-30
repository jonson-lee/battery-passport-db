-- PostgreSQL schema entry point for psql. Apply to a new database in dependency order.
CREATE EXTENSION IF NOT EXISTS btree_gist;

\ir 01_upstream.sql
\ir 02_module4.sql
\ir 02_module5.sql
\ir 03_constraints.sql
\ir 04_assessment_integrity.sql
\ir 04_pack_integrity.sql
\ir 05_views.sql
\ir 04_lease_events.sql
\ir 04_contract_terms.sql
\ir 04_occupied_pack.sql
\ir 06_indexes.sql
