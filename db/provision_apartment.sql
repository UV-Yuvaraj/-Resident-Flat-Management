-- =============================================================================
-- SMART GATE — Provision one apartment schema
--
-- Precondition: a platform.societies row exists with status = 'provisioning' and
-- schema_name = the value passed below (the super admin's "Create apartment"
-- request inserts it).
--
-- Usage (as the owner role that ran db/platform.sql):
--   psql -d smartgate -v ON_ERROR_STOP=1 -v apt_schema=apt_green_park \
--        -f db/provision_apartment.sql
--
-- Everything runs in one transaction: on any error the schema, the role and the
-- status change are all rolled back. The API can do the same steps itself:
-- BEGIN; prepare; SET LOCAL search_path; run db/tenant/schema.sql; finish; COMMIT.
-- =============================================================================

\set ON_ERROR_STOP on

BEGIN;

SELECT platform.prepare_apartment_schema(:'apt_schema');

SET LOCAL search_path TO :"apt_schema", extensions;

-- Every tenant migration, in order. Add new migration files to this list.
\ir tenant/schema.sql
\ir tenant/migrations/0002_visitor_gate.sql
\ir tenant/migrations/0003_accounting_finance.sql
\ir tenant/migrations/0004_maintenance_helpdesk.sql
\ir tenant/migrations/0005_vendor_help.sql
\ir tenant/migrations/0006_amenities_booking.sql
\ir tenant/migrations/0007_vehicle_parking.sql
\ir tenant/migrations/0008_communication.sql
\ir tenant/migrations/0009_facility_utility.sql
\ir tenant/migrations/0010_reports_analytics.sql

-- The number of the last migration above
SELECT platform.finish_apartment_schema(:'apt_schema', 10);

COMMIT;
