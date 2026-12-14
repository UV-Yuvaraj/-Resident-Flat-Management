-- =============================================================================
-- SMART GATE — Set up an empty database
--
-- Usage (as the owner role; it needs CREATEROLE for migration 0):
--   createdb smartgate
--   psql -d smartgate -v ON_ERROR_STOP=1 -f db/setup.sql
--
-- Runs every migration in order, then the reference data. Each file is its own
-- transaction, so a failure leaves the database at the last migration that finished
-- (see schema_migrations). Add new migration files to the end of the list.
--
-- Creating an apartment afterwards is one INSERT by the API (DB.md §4):
--   INSERT INTO app.societies (code, name, …) VALUES ('green-park', 'Green Park', …);
-- =============================================================================

\set ON_ERROR_STOP on

\ir migrations/0000_platform.sql
\ir migrations/0001_resident_flat.sql
\ir migrations/0002_visitor_gate.sql
\ir migrations/0003_accounting_finance.sql
\ir migrations/0004_maintenance_helpdesk.sql
\ir migrations/0005_vendor_help.sql
\ir migrations/0006_amenities_booking.sql
\ir migrations/0007_vehicle_parking.sql
\ir migrations/0008_communication.sql
\ir migrations/0009_facility_utility.sql
\ir migrations/0010_reports_analytics.sql
\ir migrations/0011_scale_and_analytics.sql
\ir migrations/0012_accounting_ledger_and_saas.sql

\ir seed.sql
