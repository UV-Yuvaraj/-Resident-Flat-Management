-- =============================================================================
-- SMART GATE — Platform reference data: modules, permissions, default roles
-- Run after the migrations in db/migrations/ (db/setup.sql does both).
-- Safe to re-run (existing rows are left alone).
--
-- The default role permissions reproduce the PRD §8 Roles and Permissions table.
-- Order matters: role_module_defaults must exist before any apartment switches a
-- module on, so run this file before creating the first apartment.
-- The super admin changes them later through the portal; this file only sets the
-- starting point. Each future module adds its own permissions in a migration.
-- =============================================================================

BEGIN;

-- -----------------------------------------------------------------------------
-- Modules (PRD §1). Resident & Flat is the core every other module reads from.
-- -----------------------------------------------------------------------------
INSERT INTO app.modules (code, name, is_core, sort_order, default_config, config_schema) VALUES
    ('resident_flat', 'Resident & Flat Management', true, 1,
     '{"allow_self_signup": true, "allow_bulk_import": true}',
     '{"type": "object", "additionalProperties": false, "properties": {
         "allow_self_signup": {"type": "boolean", "description": "Residents may request access from the app (FR-33)"},
         "allow_bulk_import": {"type": "boolean", "description": "Admins may upload Excel/CSV files (FR-24)"}}}'),
    ('visitor_gate',          'Visitor & Gate Management',    false, 2,  '{}', NULL),
    ('maintenance_helpdesk',  'Maintenance & Helpdesk',       false, 3,  '{}', NULL),
    ('vendor_help',           'Vendor & Domestic Help',       false, 4,  '{}', NULL),
    ('accounting_finance',    'Accounting & Finance',         false, 5,  '{}', NULL),
    ('amenities_booking',     'Amenities & Facility Booking', false, 6,  '{}', NULL),
    ('vehicle_parking',       'Vehicle & Parking',            false, 7,  '{}', NULL),
    ('communication',         'Communication',                false, 8,  '{}', NULL),
    ('facility_utility',      'Facility & Utility',           false, 9,  '{}', NULL),
    ('reports_analytics',     'Reports & Analytics',          false, 10, '{}', NULL)
ON CONFLICT (code) DO NOTHING;

-- Every other module needs Resident & Flat
INSERT INTO app.module_dependencies (module_code, requires_code)
SELECT code, 'resident_flat' FROM app.modules WHERE code <> 'resident_flat'
ON CONFLICT DO NOTHING;


-- -----------------------------------------------------------------------------
-- Permissions for Resident & Flat Management
-- "delete" means deactivate or remove from a flat; nothing with history is erased.
-- -----------------------------------------------------------------------------
INSERT INTO app.permissions
    (code, module_code, resource, action, description, allowed_base_codes, guardrail_reason) VALUES
    ('resident_flat.structure.create', 'resident_flat', 'structure', 'create',
        'Create blocks, floors and flats', ARRAY['society_admin'], 'Only society admins manage the building structure'),
    ('resident_flat.structure.read',   'resident_flat', 'structure', 'read',
        'View blocks, floors and flats', NULL, NULL),
    ('resident_flat.structure.update', 'resident_flat', 'structure', 'update',
        'Edit blocks, floors and flats, override occupancy', ARRAY['society_admin'], 'Only society admins manage the building structure'),
    ('resident_flat.structure.delete', 'resident_flat', 'structure', 'delete',
        'Deactivate blocks, floors and flats', ARRAY['society_admin'], 'Only society admins manage the building structure'),

    ('resident_flat.residents.create', 'resident_flat', 'residents', 'create',
        'Add residents and family members', NULL, NULL),
    ('resident_flat.residents.read',   'resident_flat', 'residents', 'read',
        'View residents (name, flat, photo)', NULL, NULL),
    ('resident_flat.residents.update', 'resident_flat', 'residents', 'update',
        'Edit resident details', NULL, NULL),
    ('resident_flat.residents.delete', 'resident_flat', 'residents', 'delete',
        'Deactivate residents or remove family members from a flat', NULL, NULL),
    ('resident_flat.residents.view_full', 'resident_flat', 'residents', 'view_full',
        'See full mobile numbers and contact details',
        ARRAY['society_admin', 'accountant', 'owner', 'tenant', 'family'],
        'Guard roles never see full mobile numbers (RULE-09)'),

    ('resident_flat.tenants.create',   'resident_flat', 'tenants', 'create',
        'Add a tenant to a flat', ARRAY['society_admin', 'owner'], 'Only owners and society admins add tenants (BR-09)'),
    ('resident_flat.tenants.move_out', 'resident_flat', 'tenants', 'move_out',
        'Record a tenant''s move-out', ARRAY['society_admin', 'owner'], 'Only owners and society admins record move-outs'),

    ('resident_flat.requests.read',    'resident_flat', 'requests', 'read',
        'View the approvals queue', ARRAY['society_admin'], 'Only society admins review join requests (RULE-05)'),
    ('resident_flat.requests.approve', 'resident_flat', 'requests', 'approve',
        'Approve, reject or ask for more information', ARRAY['society_admin'], 'Only society admins approve residents (RULE-05)'),

    ('resident_flat.imports.import',   'resident_flat', 'imports', 'import',
        'Upload and confirm bulk imports', ARRAY['society_admin'], 'Only society admins import data'),
    ('resident_flat.imports.read',     'resident_flat', 'imports', 'read',
        'View import history and error reports', ARRAY['society_admin'], 'Only society admins import data'),

    ('resident_flat.directory.export', 'resident_flat', 'directory', 'export',
        'Export the resident list to Excel or PDF', ARRAY['society_admin', 'accountant'], 'Exports contain personal data of every resident'),

    ('resident_flat.ownership.transfer', 'resident_flat', 'ownership', 'transfer',
        'Record a change of owner', ARRAY['society_admin'], 'Only society admins record ownership changes'),

    ('resident_flat.audit.read',       'resident_flat', 'audit', 'read',
        'View the audit log', ARRAY['society_admin'], 'Only society admins view the audit log'),

    ('resident_flat.settings.read',    'resident_flat', 'settings', 'read',
        'View apartment settings', ARRAY['society_admin'], 'Only society admins manage settings'),
    ('resident_flat.settings.update',  'resident_flat', 'settings', 'update',
        'Change apartment settings', ARRAY['society_admin'], 'Only society admins manage settings'),

    -- Lets the apartment's admin choose which modules each role sees. The super admin can
    -- take this away from an apartment (deny override, or the apartment's own admin role).
    ('resident_flat.module_access.read',   'resident_flat', 'module_access', 'read',
        'See which modules each role can open', ARRAY['society_admin'], 'Only society admins manage module access'),
    ('resident_flat.module_access.update', 'resident_flat', 'module_access', 'update',
        'Choose which switched-on modules each role can open', ARRAY['society_admin'], 'Only society admins manage module access')
ON CONFLICT (code) DO NOTHING;


-- -----------------------------------------------------------------------------
-- Permissions for Visitor & Gate Management  (docs/modules/visitor-gate.md)
-- -----------------------------------------------------------------------------
INSERT INTO app.permissions
    (code, module_code, resource, action, description, allowed_base_codes, guardrail_reason) VALUES
    ('visitor_gate.visits.create',  'visitor_gate', 'visits', 'create',
        'Log a visitor arriving at the gate', ARRAY['society_admin', 'security_supervisor', 'guard'],
        'Only gate staff log arrivals'),
    ('visitor_gate.visits.read',    'visitor_gate', 'visits', 'read',
        'View the visitor log', NULL, NULL),
    ('visitor_gate.visits.update',  'visitor_gate', 'visits', 'update',
        'Record entry and exit, correct visit details', ARRAY['society_admin', 'security_supervisor', 'guard'],
        'Only gate staff record entry and exit'),
    ('visitor_gate.visits.approve', 'visitor_gate', 'visits', 'approve',
        'Let a waiting visitor in, turn them away, or ask to leave a delivery at the gate',
        ARRAY['society_admin', 'owner', 'tenant', 'family'],
        'Only the flat''s residents decide who comes in'),
    ('visitor_gate.visits.export',  'visitor_gate', 'visits', 'export',
        'Export the visitor log', ARRAY['society_admin', 'security_supervisor'],
        'The visitor log contains personal data'),
    ('visitor_gate.passes.create',  'visitor_gate', 'passes', 'create',
        'Pre-approve a guest and share a gate code', ARRAY['society_admin', 'owner', 'tenant', 'family'],
        'Only residents pre-approve their guests'),
    ('visitor_gate.passes.read',    'visitor_gate', 'passes', 'read',
        'View and verify gate passes', NULL, NULL),
    ('visitor_gate.passes.delete',  'visitor_gate', 'passes', 'delete',
        'Cancel a gate pass', ARRAY['society_admin', 'owner', 'tenant', 'family'],
        'Only residents cancel their passes'),
    ('visitor_gate.gates.create',   'visitor_gate', 'gates', 'create',
        'Add a gate', ARRAY['society_admin'], 'Only society admins manage gates'),
    ('visitor_gate.gates.read',     'visitor_gate', 'gates', 'read',
        'View gates', NULL, NULL),
    ('visitor_gate.gates.update',   'visitor_gate', 'gates', 'update',
        'Rename a gate', ARRAY['society_admin'], 'Only society admins manage gates'),
    ('visitor_gate.gates.delete',   'visitor_gate', 'gates', 'delete',
        'Deactivate a gate', ARRAY['society_admin'], 'Only society admins manage gates'),
    ('visitor_gate.blocklist.create', 'visitor_gate', 'blocklist', 'create',
        'Block a visitor by mobile number', ARRAY['society_admin', 'security_supervisor'],
        'Only admins and supervisors block visitors'),
    ('visitor_gate.blocklist.read',   'visitor_gate', 'blocklist', 'read',
        'See blocked visitors', ARRAY['society_admin', 'security_supervisor', 'guard'],
        'Only gate staff see the blocklist'),
    ('visitor_gate.blocklist.delete', 'visitor_gate', 'blocklist', 'delete',
        'Unblock a visitor', ARRAY['society_admin', 'security_supervisor'],
        'Only admins and supervisors unblock visitors')
ON CONFLICT (code) DO NOTHING;


-- -----------------------------------------------------------------------------
-- Permissions for Accounting & Finance  (docs/modules/accounting-finance.md)
-- -----------------------------------------------------------------------------
INSERT INTO app.permissions
    (code, module_code, resource, action, description, allowed_base_codes, guardrail_reason) VALUES
    ('accounting_finance.charges.create', 'accounting_finance', 'charges', 'create',
        'Add a charge head (maintenance, sinking fund …)', ARRAY['society_admin', 'accountant'], 'Only finance staff set charges'),
    ('accounting_finance.charges.read',   'accounting_finance', 'charges', 'read',
        'View charge heads and rates', ARRAY['society_admin', 'accountant'], 'Only finance staff see the rate setup'),
    ('accounting_finance.charges.update', 'accounting_finance', 'charges', 'update',
        'Change charge heads and rates', ARRAY['society_admin', 'accountant'], 'Only finance staff set charges'),
    ('accounting_finance.charges.delete', 'accounting_finance', 'charges', 'delete',
        'Deactivate a charge head', ARRAY['society_admin', 'accountant'], 'Only finance staff set charges'),
    ('accounting_finance.bills.create',   'accounting_finance', 'bills', 'create',
        'Generate draft bills for a cycle, or an ad hoc bill', ARRAY['society_admin', 'accountant'], 'Only finance staff create bills'),
    ('accounting_finance.bills.read',     'accounting_finance', 'bills', 'read',
        'View bills', NULL, NULL),
    ('accounting_finance.bills.update',   'accounting_finance', 'bills', 'update',
        'Edit draft bills, add late fees, cancel a bill', ARRAY['society_admin', 'accountant'], 'Only finance staff change bills'),
    ('accounting_finance.bills.issue',    'accounting_finance', 'bills', 'issue',
        'Issue a billing cycle to residents', ARRAY['society_admin', 'accountant'], 'Only finance staff issue bills'),
    ('accounting_finance.bills.export',   'accounting_finance', 'bills', 'export',
        'Export bills and dues', ARRAY['society_admin', 'accountant'], 'Only finance staff export finance data'),
    ('accounting_finance.payments.create', 'accounting_finance', 'payments', 'create',
        'Pay online, or record an offline payment', ARRAY['society_admin', 'accountant', 'owner', 'tenant'],
        'Only finance staff and the paying household take payments'),
    ('accounting_finance.payments.read',   'accounting_finance', 'payments', 'read',
        'View payments and receipts', NULL, NULL),
    ('accounting_finance.payments.refund', 'accounting_finance', 'payments', 'refund',
        'Refund a payment or mark a cheque bounced', ARRAY['society_admin', 'accountant'], 'Only finance staff reverse payments'),
    ('accounting_finance.payments.export', 'accounting_finance', 'payments', 'export',
        'Export collections', ARRAY['society_admin', 'accountant'], 'Only finance staff export finance data'),
    ('accounting_finance.expenses.create', 'accounting_finance', 'expenses', 'create',
        'Record a society expense', ARRAY['society_admin', 'accountant'], 'Only finance staff record expenses'),
    ('accounting_finance.expenses.read',   'accounting_finance', 'expenses', 'read',
        'View society expenses', ARRAY['society_admin', 'accountant'], 'Only finance staff see expenses'),
    ('accounting_finance.expenses.update', 'accounting_finance', 'expenses', 'update',
        'Edit an expense, mark it paid', ARRAY['society_admin', 'accountant'], 'Only finance staff edit expenses'),
    ('accounting_finance.expenses.approve', 'accounting_finance', 'expenses', 'approve',
        'Approve or reject an expense', ARRAY['society_admin'], 'Only society admins approve spending'),
    ('accounting_finance.settings.read',   'accounting_finance', 'settings', 'read',
        'View finance settings', ARRAY['society_admin', 'accountant'], 'Only finance staff see finance settings'),
    ('accounting_finance.settings.update', 'accounting_finance', 'settings', 'update',
        'Change prefixes, late fee rules, GSTIN', ARRAY['society_admin'], 'Only society admins change finance settings'),
    ('accounting_finance.ledger.create', 'accounting_finance', 'ledger', 'create',
        'Create ledger accounts and draft journal entries', ARRAY['society_admin', 'accountant'], 'Only finance staff manage ledger entries'),
    ('accounting_finance.ledger.read',   'accounting_finance', 'ledger', 'read',
        'View Chart of Accounts, Trial Balance, P&L and Balance Sheet', ARRAY['society_admin', 'accountant'], 'Only finance staff view books'),
    ('accounting_finance.ledger.update', 'accounting_finance', 'ledger', 'update',
        'Post or reverse journal entries', ARRAY['society_admin', 'accountant'], 'Only finance staff post journal entries'),
    ('accounting_finance.ledger.export', 'accounting_finance', 'ledger', 'export',
        'Export Tally XML / ledger statements', ARRAY['society_admin', 'accountant'], 'Only finance staff export accounting books'),
    ('accounting_finance.reconciliation.create', 'accounting_finance', 'reconciliation', 'create',
        'Upload bank statements and match UTR transactions', ARRAY['society_admin', 'accountant'], 'Only finance staff reconcile bank statements'),
    ('accounting_finance.reconciliation.read',   'accounting_finance', 'reconciliation', 'read',
        'View bank reconciliation status', ARRAY['society_admin', 'accountant'], 'Only finance staff view bank statements')
ON CONFLICT (code) DO NOTHING;


-- -----------------------------------------------------------------------------
-- Permissions for Maintenance & Helpdesk  (docs/modules/maintenance-helpdesk.md)
-- -----------------------------------------------------------------------------
INSERT INTO app.permissions
    (code, module_code, resource, action, description, allowed_base_codes, guardrail_reason) VALUES
    ('maintenance_helpdesk.tickets.create',  'maintenance_helpdesk', 'tickets', 'create',
        'Raise a complaint', NULL, NULL),
    ('maintenance_helpdesk.tickets.read',    'maintenance_helpdesk', 'tickets', 'read',
        'View complaints', NULL, NULL),
    ('maintenance_helpdesk.tickets.update',  'maintenance_helpdesk', 'tickets', 'update',
        'Change status, priority or details; residents: confirm, reopen or rate', NULL, NULL),
    ('maintenance_helpdesk.tickets.assign',  'maintenance_helpdesk', 'tickets', 'assign',
        'Assign or reassign a complaint', ARRAY['society_admin', 'facility_manager', 'security_supervisor'],
        'Only staff who manage work assign complaints'),
    ('maintenance_helpdesk.tickets.comment', 'maintenance_helpdesk', 'tickets', 'comment',
        'Reply on a complaint', NULL, NULL),
    ('maintenance_helpdesk.tickets.view_full', 'maintenance_helpdesk', 'tickets', 'view_full',
        'See and write internal staff notes',
        ARRAY['society_admin', 'facility_manager', 'security_supervisor', 'accountant', 'guard'],
        'Residents never see internal staff notes'),
    ('maintenance_helpdesk.tickets.delete',  'maintenance_helpdesk', 'tickets', 'delete',
        'Cancel a complaint', NULL, NULL),
    ('maintenance_helpdesk.tickets.export',  'maintenance_helpdesk', 'tickets', 'export',
        'Export complaints and SLA report', ARRAY['society_admin', 'facility_manager'], 'Only admins and facility managers export'),
    ('maintenance_helpdesk.categories.create', 'maintenance_helpdesk', 'categories', 'create',
        'Add a complaint category', ARRAY['society_admin', 'facility_manager'], 'Only admins and facility managers set categories'),
    ('maintenance_helpdesk.categories.read',   'maintenance_helpdesk', 'categories', 'read',
        'View complaint categories', NULL, NULL),
    ('maintenance_helpdesk.categories.update', 'maintenance_helpdesk', 'categories', 'update',
        'Change a category, its SLA or default assignee', ARRAY['society_admin', 'facility_manager'], 'Only admins and facility managers set categories'),
    ('maintenance_helpdesk.categories.delete', 'maintenance_helpdesk', 'categories', 'delete',
        'Deactivate a category', ARRAY['society_admin', 'facility_manager'], 'Only admins and facility managers set categories'),
    ('maintenance_helpdesk.settings.update',   'maintenance_helpdesk', 'settings', 'update',
        'Change ticket prefix, auto-close and reopen rules', ARRAY['society_admin'], 'Only society admins change helpdesk settings')
ON CONFLICT (code) DO NOTHING;


-- -----------------------------------------------------------------------------
-- Permissions for Vendor & Domestic Help  (docs/modules/vendor-help.md)
-- -----------------------------------------------------------------------------
INSERT INTO app.permissions
    (code, module_code, resource, action, description, allowed_base_codes, guardrail_reason) VALUES
    ('vendor_help.helpers.create',  'vendor_help', 'helpers', 'create',
        'Register a daily helper, or add one to a flat', ARRAY['society_admin', 'security_supervisor', 'owner', 'tenant'],
        'Only gate supervisors and the household register helpers'),
    ('vendor_help.helpers.read',    'vendor_help', 'helpers', 'read',
        'View daily helpers', NULL, NULL),
    ('vendor_help.helpers.update',  'vendor_help', 'helpers', 'update',
        'Edit a helper or their working days', ARRAY['society_admin', 'security_supervisor', 'owner', 'tenant'],
        'Only gate supervisors and the household edit helpers'),
    ('vendor_help.helpers.delete',  'vendor_help', 'helpers', 'delete',
        'Remove a helper from a flat, or deactivate them', ARRAY['society_admin', 'security_supervisor', 'owner', 'tenant'],
        'Only gate supervisors and the household remove helpers'),
    ('vendor_help.helpers.approve', 'vendor_help', 'helpers', 'approve',
        'Record police verification, block or unblock a helper', ARRAY['society_admin', 'security_supervisor'],
        'Only admins and supervisors verify or block helpers'),
    ('vendor_help.attendance.create', 'vendor_help', 'attendance', 'create',
        'Mark a helper''s entry and exit at the gate', ARRAY['society_admin', 'security_supervisor', 'guard'],
        'Only gate staff mark attendance'),
    ('vendor_help.attendance.read',   'vendor_help', 'attendance', 'read',
        'View helper attendance', NULL, NULL),
    ('vendor_help.reviews.create',  'vendor_help', 'reviews', 'create',
        'Rate a helper', ARRAY['society_admin', 'owner', 'tenant', 'family'], 'Only residents rate helpers'),
    ('vendor_help.reviews.read',    'vendor_help', 'reviews', 'read',
        'Read helper ratings', NULL, NULL),
    ('vendor_help.vendors.create',  'vendor_help', 'vendors', 'create',
        'Add a society vendor', ARRAY['society_admin', 'facility_manager'], 'Only admins and facility managers manage vendors'),
    ('vendor_help.vendors.read',    'vendor_help', 'vendors', 'read',
        'View the vendor directory', NULL, NULL),
    ('vendor_help.vendors.update',  'vendor_help', 'vendors', 'update',
        'Edit a vendor', ARRAY['society_admin', 'facility_manager'], 'Only admins and facility managers manage vendors'),
    ('vendor_help.vendors.delete',  'vendor_help', 'vendors', 'delete',
        'Deactivate a vendor', ARRAY['society_admin', 'facility_manager'], 'Only admins and facility managers manage vendors'),
    ('vendor_help.contracts.create', 'vendor_help', 'contracts', 'create',
        'Add a vendor contract', ARRAY['society_admin', 'facility_manager'], 'Only admins and facility managers manage contracts'),
    ('vendor_help.contracts.read',   'vendor_help', 'contracts', 'read',
        'View vendor contracts', ARRAY['society_admin', 'facility_manager', 'accountant'], 'Contracts contain commercial terms'),
    ('vendor_help.contracts.update', 'vendor_help', 'contracts', 'update',
        'Renew, end or edit a contract', ARRAY['society_admin', 'facility_manager'], 'Only admins and facility managers manage contracts')
ON CONFLICT (code) DO NOTHING;


-- -----------------------------------------------------------------------------
-- Permissions for Amenities & Facility Booking  (docs/modules/amenities-booking.md)
-- -----------------------------------------------------------------------------
INSERT INTO app.permissions
    (code, module_code, resource, action, description, allowed_base_codes, guardrail_reason) VALUES
    ('amenities_booking.amenities.create', 'amenities_booking', 'amenities', 'create',
        'Add an amenity', ARRAY['society_admin', 'facility_manager'], 'Only admins and facility managers manage amenities'),
    ('amenities_booking.amenities.read',   'amenities_booking', 'amenities', 'read',
        'View amenities, timings and rules', NULL, NULL),
    ('amenities_booking.amenities.update', 'amenities_booking', 'amenities', 'update',
        'Change an amenity, its timings, fees, or close it for a period', ARRAY['society_admin', 'facility_manager'],
        'Only admins and facility managers manage amenities'),
    ('amenities_booking.amenities.delete', 'amenities_booking', 'amenities', 'delete',
        'Deactivate an amenity', ARRAY['society_admin', 'facility_manager'], 'Only admins and facility managers manage amenities'),
    ('amenities_booking.bookings.create',  'amenities_booking', 'bookings', 'create',
        'Book an amenity', ARRAY['society_admin', 'facility_manager', 'owner', 'tenant', 'family'],
        'Gate and finance staff do not book amenities'),
    ('amenities_booking.bookings.read',    'amenities_booking', 'bookings', 'read',
        'View bookings', NULL, NULL),
    ('amenities_booking.bookings.update',  'amenities_booking', 'bookings', 'update',
        'Mark a booking completed or no-show, edit it', ARRAY['society_admin', 'facility_manager'],
        'Only admins and facility managers change bookings'),
    ('amenities_booking.bookings.approve', 'amenities_booking', 'bookings', 'approve',
        'Approve or reject bookings that need approval', ARRAY['society_admin', 'facility_manager'],
        'Only admins and facility managers approve bookings'),
    ('amenities_booking.bookings.delete',  'amenities_booking', 'bookings', 'delete',
        'Cancel a booking', NULL, NULL),
    ('amenities_booking.bookings.export',  'amenities_booking', 'bookings', 'export',
        'Export bookings and usage', ARRAY['society_admin', 'facility_manager'], 'Only admins and facility managers export')
ON CONFLICT (code) DO NOTHING;


-- -----------------------------------------------------------------------------
-- Permissions for Vehicle & Parking  (docs/modules/vehicle-parking.md)
-- -----------------------------------------------------------------------------
INSERT INTO app.permissions
    (code, module_code, resource, action, description, allowed_base_codes, guardrail_reason) VALUES
    ('vehicle_parking.slots.create',  'vehicle_parking', 'slots', 'create',
        'Add parking slots', ARRAY['society_admin', 'security_supervisor'], 'Only admins and supervisors manage slots'),
    ('vehicle_parking.slots.read',    'vehicle_parking', 'slots', 'read',
        'View parking slots', NULL, NULL),
    ('vehicle_parking.slots.update',  'vehicle_parking', 'slots', 'update',
        'Edit or block a slot', ARRAY['society_admin', 'security_supervisor'], 'Only admins and supervisors manage slots'),
    ('vehicle_parking.slots.delete',  'vehicle_parking', 'slots', 'delete',
        'Deactivate a slot', ARRAY['society_admin', 'security_supervisor'], 'Only admins and supervisors manage slots'),
    ('vehicle_parking.allotments.create', 'vehicle_parking', 'allotments', 'create',
        'Allot a slot to a flat', ARRAY['society_admin', 'security_supervisor'], 'Only admins and supervisors allot slots'),
    ('vehicle_parking.allotments.read',   'vehicle_parking', 'allotments', 'read',
        'View slot allotments', NULL, NULL),
    ('vehicle_parking.allotments.update', 'vehicle_parking', 'allotments', 'update',
        'End or change an allotment', ARRAY['society_admin', 'security_supervisor'], 'Only admins and supervisors allot slots'),
    ('vehicle_parking.vehicles.create', 'vehicle_parking', 'vehicles', 'create',
        'Register a vehicle', ARRAY['society_admin', 'security_supervisor', 'owner', 'tenant'],
        'Only supervisors and the household register vehicles'),
    ('vehicle_parking.vehicles.read',   'vehicle_parking', 'vehicles', 'read',
        'Look up vehicles', NULL, NULL),
    ('vehicle_parking.vehicles.update', 'vehicle_parking', 'vehicles', 'update',
        'Edit a vehicle or its sticker', ARRAY['society_admin', 'security_supervisor', 'owner', 'tenant'],
        'Only supervisors and the household edit vehicles'),
    ('vehicle_parking.vehicles.delete', 'vehicle_parking', 'vehicles', 'delete',
        'Remove a vehicle', ARRAY['society_admin', 'security_supervisor', 'owner', 'tenant'],
        'Only supervisors and the household remove vehicles'),
    ('vehicle_parking.movements.create', 'vehicle_parking', 'movements', 'create',
        'Log a vehicle in or out at the gate', ARRAY['society_admin', 'security_supervisor', 'guard'],
        'Only gate staff log vehicles'),
    ('vehicle_parking.movements.read',   'vehicle_parking', 'movements', 'read',
        'View vehicle movements', ARRAY['society_admin', 'security_supervisor', 'guard'],
        'Movement logs are for gate staff'),
    ('vehicle_parking.violations.create', 'vehicle_parking', 'violations', 'create',
        'Report a parking violation', ARRAY['society_admin', 'security_supervisor', 'guard'],
        'Only gate staff report violations'),
    ('vehicle_parking.violations.read',   'vehicle_parking', 'violations', 'read',
        'View parking violations', NULL, NULL),
    ('vehicle_parking.violations.update', 'vehicle_parking', 'violations', 'update',
        'Resolve or dismiss a violation', ARRAY['society_admin', 'security_supervisor'],
        'Only admins and supervisors resolve violations')
ON CONFLICT (code) DO NOTHING;


-- -----------------------------------------------------------------------------
-- Permissions for Communication  (docs/modules/communication.md)
-- -----------------------------------------------------------------------------
INSERT INTO app.permissions
    (code, module_code, resource, action, description, allowed_base_codes, guardrail_reason) VALUES
    ('communication.notices.create', 'communication', 'notices', 'create',
        'Write and publish a notice', ARRAY['society_admin', 'accountant', 'security_supervisor', 'facility_manager'],
        'Only staff publish notices'),
    ('communication.notices.read',   'communication', 'notices', 'read',
        'Read notices', NULL, NULL),
    ('communication.notices.update', 'communication', 'notices', 'update',
        'Edit a notice', ARRAY['society_admin', 'accountant', 'security_supervisor', 'facility_manager'],
        'Only staff edit notices'),
    ('communication.notices.delete', 'communication', 'notices', 'delete',
        'Archive a notice', ARRAY['society_admin', 'accountant', 'security_supervisor', 'facility_manager'],
        'Only staff archive notices'),
    ('communication.polls.create',   'communication', 'polls', 'create',
        'Create a poll', ARRAY['society_admin'], 'Only society admins run polls'),
    ('communication.polls.read',     'communication', 'polls', 'read',
        'See polls and results', NULL, NULL),
    ('communication.polls.update',   'communication', 'polls', 'update',
        'Open, close or cancel a poll', ARRAY['society_admin'], 'Only society admins run polls'),
    ('communication.polls.vote',     'communication', 'polls', 'vote',
        'Vote in a poll', ARRAY['society_admin', 'owner', 'tenant', 'family'], 'Only residents vote'),
    ('communication.documents.create', 'communication', 'documents', 'create',
        'Upload a society document', ARRAY['society_admin'], 'Only society admins publish documents'),
    ('communication.documents.read',   'communication', 'documents', 'read',
        'Read society documents', NULL, NULL),
    ('communication.documents.update', 'communication', 'documents', 'update',
        'Replace or edit a document', ARRAY['society_admin'], 'Only society admins publish documents'),
    ('communication.documents.delete', 'communication', 'documents', 'delete',
        'Withdraw a document', ARRAY['society_admin'], 'Only society admins publish documents')
ON CONFLICT (code) DO NOTHING;


-- -----------------------------------------------------------------------------
-- Permissions for Facility & Utility  (docs/modules/facility-utility.md)
-- -----------------------------------------------------------------------------
INSERT INTO app.permissions
    (code, module_code, resource, action, description, allowed_base_codes, guardrail_reason) VALUES
    ('facility_utility.assets.create', 'facility_utility', 'assets', 'create',
        'Add an asset', ARRAY['society_admin', 'facility_manager'], 'Only admins and facility managers manage assets'),
    ('facility_utility.assets.read',   'facility_utility', 'assets', 'read',
        'View assets, warranty and AMC', ARRAY['society_admin', 'facility_manager'], 'Asset records are for facility staff'),
    ('facility_utility.assets.update', 'facility_utility', 'assets', 'update',
        'Edit an asset or its status', ARRAY['society_admin', 'facility_manager'], 'Only admins and facility managers manage assets'),
    ('facility_utility.assets.delete', 'facility_utility', 'assets', 'delete',
        'Retire an asset', ARRAY['society_admin', 'facility_manager'], 'Only admins and facility managers manage assets'),
    ('facility_utility.maintenance.create', 'facility_utility', 'maintenance', 'create',
        'Log maintenance work, add a schedule', ARRAY['society_admin', 'facility_manager'], 'Only facility staff log maintenance'),
    ('facility_utility.maintenance.read',   'facility_utility', 'maintenance', 'read',
        'View schedules and maintenance history', ARRAY['society_admin', 'facility_manager'], 'Maintenance records are for facility staff'),
    ('facility_utility.maintenance.update', 'facility_utility', 'maintenance', 'update',
        'Change a maintenance schedule', ARRAY['society_admin', 'facility_manager'], 'Only facility staff change schedules'),
    ('facility_utility.meters.create', 'facility_utility', 'meters', 'create',
        'Add a meter', ARRAY['society_admin', 'facility_manager'], 'Only admins and facility managers manage meters'),
    ('facility_utility.meters.read',   'facility_utility', 'meters', 'read',
        'View meters', NULL, NULL),
    ('facility_utility.meters.update', 'facility_utility', 'meters', 'update',
        'Edit or replace a meter', ARRAY['society_admin', 'facility_manager'], 'Only admins and facility managers manage meters'),
    ('facility_utility.meters.delete', 'facility_utility', 'meters', 'delete',
        'Deactivate a meter', ARRAY['society_admin', 'facility_manager'], 'Only admins and facility managers manage meters'),
    ('facility_utility.readings.create', 'facility_utility', 'readings', 'create',
        'Enter a meter reading', ARRAY['society_admin', 'facility_manager', 'security_supervisor', 'guard'],
        'Only staff enter meter readings'),
    ('facility_utility.readings.read',   'facility_utility', 'readings', 'read',
        'View readings and consumption', NULL, NULL),
    ('facility_utility.readings.update', 'facility_utility', 'readings', 'update',
        'Correct a reading', ARRAY['society_admin', 'facility_manager'], 'Only facility staff correct readings'),
    ('facility_utility.tariffs.read',    'facility_utility', 'tariffs', 'read',
        'View utility tariffs', NULL, NULL),
    ('facility_utility.tariffs.update',  'facility_utility', 'tariffs', 'update',
        'Set utility tariffs', ARRAY['society_admin', 'facility_manager', 'accountant'], 'Only admins and finance or facility staff set tariffs')
ON CONFLICT (code) DO NOTHING;


-- -----------------------------------------------------------------------------
-- Permissions for Reports & Analytics  (docs/modules/reports-analytics.md)
-- -----------------------------------------------------------------------------
INSERT INTO app.permissions
    (code, module_code, resource, action, description, allowed_base_codes, guardrail_reason) VALUES
    ('reports_analytics.reports.read',   'reports_analytics', 'reports', 'read',
        'Open dashboards and reports', ARRAY['society_admin', 'accountant', 'security_supervisor', 'facility_manager'],
        'Society-wide reports are for staff'),
    ('reports_analytics.reports.export', 'reports_analytics', 'reports', 'export',
        'Download reports', ARRAY['society_admin', 'accountant', 'security_supervisor', 'facility_manager'],
        'Society-wide reports are for staff'),
    ('reports_analytics.schedules.create', 'reports_analytics', 'schedules', 'create',
        'Schedule a report by email', ARRAY['society_admin', 'accountant'], 'Only admins and accountants schedule reports'),
    ('reports_analytics.schedules.read',   'reports_analytics', 'schedules', 'read',
        'View scheduled reports', ARRAY['society_admin', 'accountant'], 'Only admins and accountants schedule reports'),
    ('reports_analytics.schedules.update', 'reports_analytics', 'schedules', 'update',
        'Change a scheduled report', ARRAY['society_admin', 'accountant'], 'Only admins and accountants schedule reports'),
    ('reports_analytics.schedules.delete', 'reports_analytics', 'schedules', 'delete',
        'Stop a scheduled report', ARRAY['society_admin', 'accountant'], 'Only admins and accountants schedule reports')
ON CONFLICT (code) DO NOTHING;


-- -----------------------------------------------------------------------------
-- Default roles (available to every apartment)
-- -----------------------------------------------------------------------------
INSERT INTO app.roles (society_id, code, name, kind, base_code, is_system) VALUES
    (NULL, 'society_admin',       'Society Admin',       'staff',    'society_admin',       true),
    (NULL, 'accountant',          'Accountant',          'staff',    'accountant',          true),
    (NULL, 'security_supervisor', 'Security Supervisor', 'staff',    'security_supervisor', true),
    (NULL, 'guard',               'Guard',               'staff',    'guard',               true),
    (NULL, 'facility_manager',    'Facility Manager',    'staff',    'facility_manager',    true),
    (NULL, 'owner',               'Owner',               'resident', 'owner',               true),
    (NULL, 'tenant',              'Tenant',              'resident', 'tenant',              true),
    (NULL, 'family',              'Family member',       'resident', 'family',              true)
ON CONFLICT DO NOTHING;


-- -----------------------------------------------------------------------------
-- Default role permissions (PRD §8)
-- -----------------------------------------------------------------------------

-- Society Admin: everything in every module
INSERT INTO app.role_permissions (role_id, permission_code, scope)
SELECT r.id, p.code, 'all'
  FROM app.roles r
  CROSS JOIN app.permissions p
 WHERE r.society_id IS NULL AND r.code = 'society_admin'
ON CONFLICT DO NOTHING;

INSERT INTO app.role_permissions (role_id, permission_code, scope)
SELECT r.id, g.permission_code, g.scope
  FROM (VALUES
        -- Accountant: view directory and mobile numbers, export
        ('accountant',          'resident_flat.structure.read',      'all'),
        ('accountant',          'resident_flat.residents.read',      'all'),
        ('accountant',          'resident_flat.residents.view_full', 'all'),
        ('accountant',          'resident_flat.directory.export',    'all'),
        -- Security Supervisor and Guard: name, flat, photo; mobile masked
        ('security_supervisor', 'resident_flat.structure.read',      'all'),
        ('security_supervisor', 'resident_flat.residents.read',      'all'),
        ('guard',               'resident_flat.structure.read',      'all'),
        ('guard',               'resident_flat.residents.read',      'all'),
        -- Owner: own flat; add/edit household, add tenant, record tenant move-out
        ('owner',  'resident_flat.structure.read',      'own_flat'),
        ('owner',  'resident_flat.residents.read',      'own_flat'),
        ('owner',  'resident_flat.residents.view_full', 'own_flat'),
        ('owner',  'resident_flat.residents.create',    'own_flat'),
        ('owner',  'resident_flat.residents.update',    'own_flat'),
        ('owner',  'resident_flat.residents.delete',    'own_flat'),
        ('owner',  'resident_flat.tenants.create',      'own_flat'),
        ('owner',  'resident_flat.tenants.move_out',    'own_flat'),
        -- Tenant: own flat; add/edit own family
        ('tenant', 'resident_flat.structure.read',      'own_flat'),
        ('tenant', 'resident_flat.residents.read',      'own_flat'),
        ('tenant', 'resident_flat.residents.view_full', 'own_flat'),
        ('tenant', 'resident_flat.residents.create',    'own_flat'),
        ('tenant', 'resident_flat.residents.update',    'own_flat'),
        ('tenant', 'resident_flat.residents.delete',    'own_flat'),
        -- Family member: view own flat; edit own profile (FR-23)
        ('family', 'resident_flat.structure.read',      'own_flat'),
        ('family', 'resident_flat.residents.read',      'own_flat'),
        ('family', 'resident_flat.residents.view_full', 'own_flat'),
        ('family', 'resident_flat.residents.update',    'self'),
        -- Facility Manager: see flats and residents to work complaints
        ('facility_manager', 'resident_flat.structure.read', 'all'),
        ('facility_manager', 'resident_flat.residents.read', 'all')
       ) AS g (role_code, permission_code, scope)
  JOIN app.roles r ON r.society_id IS NULL AND r.code = g.role_code
ON CONFLICT DO NOTHING;

-- Default grants for Visitor & Gate, Accounting & Finance, Maintenance & Helpdesk
INSERT INTO app.role_permissions (role_id, permission_code, scope)
SELECT r.id, g.permission_code, g.scope
  FROM (VALUES
        -- Visitor & Gate: supervisor runs the gate, guards log visitors, residents decide
        ('security_supervisor', 'visitor_gate.visits.create',     'all'),
        ('security_supervisor', 'visitor_gate.visits.read',       'all'),
        ('security_supervisor', 'visitor_gate.visits.update',     'all'),
        ('security_supervisor', 'visitor_gate.visits.export',     'all'),
        ('security_supervisor', 'visitor_gate.passes.read',       'all'),
        ('security_supervisor', 'visitor_gate.gates.read',        'all'),
        ('security_supervisor', 'visitor_gate.blocklist.create',  'all'),
        ('security_supervisor', 'visitor_gate.blocklist.read',    'all'),
        ('security_supervisor', 'visitor_gate.blocklist.delete',  'all'),
        ('guard',  'visitor_gate.visits.create',    'all'),
        ('guard',  'visitor_gate.visits.read',      'all'),
        ('guard',  'visitor_gate.visits.update',    'all'),
        ('guard',  'visitor_gate.passes.read',      'all'),
        ('guard',  'visitor_gate.gates.read',       'all'),
        ('guard',  'visitor_gate.blocklist.read',   'all'),
        ('owner',  'visitor_gate.visits.read',      'own_flat'),
        ('owner',  'visitor_gate.visits.approve',   'own_flat'),
        ('owner',  'visitor_gate.passes.create',    'own_flat'),
        ('owner',  'visitor_gate.passes.read',      'own_flat'),
        ('owner',  'visitor_gate.passes.delete',    'own_flat'),
        ('tenant', 'visitor_gate.visits.read',      'own_flat'),
        ('tenant', 'visitor_gate.visits.approve',   'own_flat'),
        ('tenant', 'visitor_gate.passes.create',    'own_flat'),
        ('tenant', 'visitor_gate.passes.read',      'own_flat'),
        ('tenant', 'visitor_gate.passes.delete',    'own_flat'),
        ('family', 'visitor_gate.visits.read',      'own_flat'),
        ('family', 'visitor_gate.visits.approve',   'own_flat'),
        ('family', 'visitor_gate.passes.create',    'own_flat'),
        ('family', 'visitor_gate.passes.read',      'own_flat'),
        ('family', 'visitor_gate.passes.delete',    'own_flat'),

        -- Accounting & Finance: accountant runs billing; owner and tenant see and pay their bills
        ('accountant', 'accounting_finance.charges.create',  'all'),
        ('accountant', 'accounting_finance.charges.read',    'all'),
        ('accountant', 'accounting_finance.charges.update',  'all'),
        ('accountant', 'accounting_finance.charges.delete',  'all'),
        ('accountant', 'accounting_finance.bills.create',    'all'),
        ('accountant', 'accounting_finance.bills.read',      'all'),
        ('accountant', 'accounting_finance.bills.update',    'all'),
        ('accountant', 'accounting_finance.bills.issue',     'all'),
        ('accountant', 'accounting_finance.bills.export',    'all'),
        ('accountant', 'accounting_finance.payments.create', 'all'),
        ('accountant', 'accounting_finance.payments.read',   'all'),
        ('accountant', 'accounting_finance.payments.refund', 'all'),
        ('accountant', 'accounting_finance.payments.export', 'all'),
        ('accountant', 'accounting_finance.expenses.create', 'all'),
        ('accountant', 'accounting_finance.expenses.read',   'all'),
        ('accountant', 'accounting_finance.expenses.update', 'all'),
        ('accountant', 'accounting_finance.settings.read',   'all'),
        ('accountant', 'accounting_finance.ledger.create',   'all'),
        ('accountant', 'accounting_finance.ledger.read',     'all'),
        ('accountant', 'accounting_finance.ledger.update',   'all'),
        ('accountant', 'accounting_finance.ledger.export',   'all'),
        ('accountant', 'accounting_finance.reconciliation.create', 'all'),
        ('accountant', 'accounting_finance.reconciliation.read',   'all'),
        ('owner',  'accounting_finance.bills.read',      'own_flat'),
        ('owner',  'accounting_finance.payments.create', 'own_flat'),
        ('owner',  'accounting_finance.payments.read',   'own_flat'),
        ('tenant', 'accounting_finance.bills.read',      'own_flat'),
        ('tenant', 'accounting_finance.payments.create', 'own_flat'),
        ('tenant', 'accounting_finance.payments.read',   'own_flat'),

        -- Maintenance & Helpdesk: facility manager works complaints; residents raise and follow them
        ('facility_manager', 'maintenance_helpdesk.tickets.create',     'all'),
        ('facility_manager', 'maintenance_helpdesk.tickets.read',       'all'),
        ('facility_manager', 'maintenance_helpdesk.tickets.update',     'all'),
        ('facility_manager', 'maintenance_helpdesk.tickets.assign',     'all'),
        ('facility_manager', 'maintenance_helpdesk.tickets.comment',    'all'),
        ('facility_manager', 'maintenance_helpdesk.tickets.view_full',  'all'),
        ('facility_manager', 'maintenance_helpdesk.tickets.export',     'all'),
        ('facility_manager', 'maintenance_helpdesk.categories.create',  'all'),
        ('facility_manager', 'maintenance_helpdesk.categories.read',    'all'),
        ('facility_manager', 'maintenance_helpdesk.categories.update',  'all'),
        ('owner',  'maintenance_helpdesk.tickets.create',    'own_flat'),
        ('owner',  'maintenance_helpdesk.tickets.read',      'own_flat'),
        ('owner',  'maintenance_helpdesk.tickets.update',    'own_flat'),
        ('owner',  'maintenance_helpdesk.tickets.comment',   'own_flat'),
        ('owner',  'maintenance_helpdesk.tickets.delete',    'own_flat'),
        ('owner',  'maintenance_helpdesk.categories.read',   'own_flat'),
        ('tenant', 'maintenance_helpdesk.tickets.create',    'own_flat'),
        ('tenant', 'maintenance_helpdesk.tickets.read',      'own_flat'),
        ('tenant', 'maintenance_helpdesk.tickets.update',    'own_flat'),
        ('tenant', 'maintenance_helpdesk.tickets.comment',   'own_flat'),
        ('tenant', 'maintenance_helpdesk.tickets.delete',    'own_flat'),
        ('tenant', 'maintenance_helpdesk.categories.read',   'own_flat'),
        ('family', 'maintenance_helpdesk.tickets.create',    'own_flat'),
        ('family', 'maintenance_helpdesk.tickets.read',      'own_flat'),
        ('family', 'maintenance_helpdesk.tickets.comment',   'own_flat'),
        ('family', 'maintenance_helpdesk.categories.read',   'own_flat')
       ) AS g (role_code, permission_code, scope)
  JOIN app.roles r ON r.society_id IS NULL AND r.code = g.role_code
ON CONFLICT DO NOTHING;

-- Default grants for the remaining six modules.
-- For society-wide things (amenities, notices, vendors, tariffs), a resident's 'own_flat'
-- scope means "what is offered to my flat" (DB.md D16).
INSERT INTO app.role_permissions (role_id, permission_code, scope)
SELECT r.id, g.permission_code, g.scope
  FROM (VALUES
        -- Vendor & Domestic Help
        ('security_supervisor', 'vendor_help.helpers.create',    'all'),
        ('security_supervisor', 'vendor_help.helpers.read',      'all'),
        ('security_supervisor', 'vendor_help.helpers.update',    'all'),
        ('security_supervisor', 'vendor_help.helpers.delete',    'all'),
        ('security_supervisor', 'vendor_help.helpers.approve',   'all'),
        ('security_supervisor', 'vendor_help.attendance.create', 'all'),
        ('security_supervisor', 'vendor_help.attendance.read',   'all'),
        ('security_supervisor', 'vendor_help.vendors.read',      'all'),
        ('guard',               'vendor_help.helpers.read',      'all'),
        ('guard',               'vendor_help.attendance.create', 'all'),
        ('guard',               'vendor_help.attendance.read',   'all'),
        ('facility_manager',    'vendor_help.helpers.read',      'all'),
        ('facility_manager',    'vendor_help.vendors.create',    'all'),
        ('facility_manager',    'vendor_help.vendors.read',      'all'),
        ('facility_manager',    'vendor_help.vendors.update',    'all'),
        ('facility_manager',    'vendor_help.vendors.delete',    'all'),
        ('facility_manager',    'vendor_help.contracts.create',  'all'),
        ('facility_manager',    'vendor_help.contracts.read',    'all'),
        ('facility_manager',    'vendor_help.contracts.update',  'all'),
        ('owner',  'vendor_help.helpers.create',   'own_flat'),
        ('owner',  'vendor_help.helpers.read',     'own_flat'),
        ('owner',  'vendor_help.helpers.update',   'own_flat'),
        ('owner',  'vendor_help.helpers.delete',   'own_flat'),
        ('owner',  'vendor_help.attendance.read',  'own_flat'),
        ('owner',  'vendor_help.reviews.create',   'own_flat'),
        ('owner',  'vendor_help.reviews.read',     'own_flat'),
        ('owner',  'vendor_help.vendors.read',     'own_flat'),
        ('tenant', 'vendor_help.helpers.create',   'own_flat'),
        ('tenant', 'vendor_help.helpers.read',     'own_flat'),
        ('tenant', 'vendor_help.helpers.update',   'own_flat'),
        ('tenant', 'vendor_help.helpers.delete',   'own_flat'),
        ('tenant', 'vendor_help.attendance.read',  'own_flat'),
        ('tenant', 'vendor_help.reviews.create',   'own_flat'),
        ('tenant', 'vendor_help.reviews.read',     'own_flat'),
        ('tenant', 'vendor_help.vendors.read',     'own_flat'),

        -- Amenities & Facility Booking
        ('facility_manager', 'amenities_booking.amenities.create', 'all'),
        ('facility_manager', 'amenities_booking.amenities.read',   'all'),
        ('facility_manager', 'amenities_booking.amenities.update', 'all'),
        ('facility_manager', 'amenities_booking.amenities.delete', 'all'),
        ('facility_manager', 'amenities_booking.bookings.create',  'all'),
        ('facility_manager', 'amenities_booking.bookings.read',    'all'),
        ('facility_manager', 'amenities_booking.bookings.update',  'all'),
        ('facility_manager', 'amenities_booking.bookings.approve', 'all'),
        ('facility_manager', 'amenities_booking.bookings.delete',  'all'),
        ('facility_manager', 'amenities_booking.bookings.export',  'all'),
        ('owner',  'amenities_booking.amenities.read',  'own_flat'),
        ('owner',  'amenities_booking.bookings.create', 'own_flat'),
        ('owner',  'amenities_booking.bookings.read',   'own_flat'),
        ('owner',  'amenities_booking.bookings.delete', 'own_flat'),
        ('tenant', 'amenities_booking.amenities.read',  'own_flat'),
        ('tenant', 'amenities_booking.bookings.create', 'own_flat'),
        ('tenant', 'amenities_booking.bookings.read',   'own_flat'),
        ('tenant', 'amenities_booking.bookings.delete', 'own_flat'),
        ('family', 'amenities_booking.amenities.read',  'own_flat'),
        ('family', 'amenities_booking.bookings.create', 'own_flat'),
        ('family', 'amenities_booking.bookings.read',   'own_flat'),
        ('family', 'amenities_booking.bookings.delete', 'own_flat'),

        -- Vehicle & Parking
        ('security_supervisor', 'vehicle_parking.slots.create',       'all'),
        ('security_supervisor', 'vehicle_parking.slots.read',         'all'),
        ('security_supervisor', 'vehicle_parking.slots.update',       'all'),
        ('security_supervisor', 'vehicle_parking.slots.delete',       'all'),
        ('security_supervisor', 'vehicle_parking.allotments.create',  'all'),
        ('security_supervisor', 'vehicle_parking.allotments.read',    'all'),
        ('security_supervisor', 'vehicle_parking.allotments.update',  'all'),
        ('security_supervisor', 'vehicle_parking.vehicles.create',    'all'),
        ('security_supervisor', 'vehicle_parking.vehicles.read',      'all'),
        ('security_supervisor', 'vehicle_parking.vehicles.update',    'all'),
        ('security_supervisor', 'vehicle_parking.vehicles.delete',    'all'),
        ('security_supervisor', 'vehicle_parking.movements.create',   'all'),
        ('security_supervisor', 'vehicle_parking.movements.read',     'all'),
        ('security_supervisor', 'vehicle_parking.violations.create',  'all'),
        ('security_supervisor', 'vehicle_parking.violations.read',    'all'),
        ('security_supervisor', 'vehicle_parking.violations.update',  'all'),
        ('guard', 'vehicle_parking.slots.read',        'all'),
        ('guard', 'vehicle_parking.allotments.read',   'all'),
        ('guard', 'vehicle_parking.vehicles.read',     'all'),
        ('guard', 'vehicle_parking.movements.create',  'all'),
        ('guard', 'vehicle_parking.movements.read',    'all'),
        ('guard', 'vehicle_parking.violations.create', 'all'),
        ('guard', 'vehicle_parking.violations.read',   'all'),
        ('owner',  'vehicle_parking.slots.read',       'own_flat'),
        ('owner',  'vehicle_parking.allotments.read',  'own_flat'),
        ('owner',  'vehicle_parking.vehicles.create',  'own_flat'),
        ('owner',  'vehicle_parking.vehicles.read',    'own_flat'),
        ('owner',  'vehicle_parking.vehicles.update',  'own_flat'),
        ('owner',  'vehicle_parking.vehicles.delete',  'own_flat'),
        ('owner',  'vehicle_parking.violations.read',  'own_flat'),
        ('tenant', 'vehicle_parking.slots.read',       'own_flat'),
        ('tenant', 'vehicle_parking.allotments.read',  'own_flat'),
        ('tenant', 'vehicle_parking.vehicles.create',  'own_flat'),
        ('tenant', 'vehicle_parking.vehicles.read',    'own_flat'),
        ('tenant', 'vehicle_parking.vehicles.update',  'own_flat'),
        ('tenant', 'vehicle_parking.vehicles.delete',  'own_flat'),
        ('tenant', 'vehicle_parking.violations.read',  'own_flat'),

        -- Communication: staff publish notices; residents read, vote and see documents
        ('accountant',          'communication.notices.create',  'all'),
        ('accountant',          'communication.notices.read',    'all'),
        ('accountant',          'communication.notices.update',  'all'),
        ('accountant',          'communication.notices.delete',  'all'),
        ('accountant',          'communication.polls.read',      'all'),
        ('accountant',          'communication.documents.read',  'all'),
        ('security_supervisor', 'communication.notices.create',  'all'),
        ('security_supervisor', 'communication.notices.read',    'all'),
        ('security_supervisor', 'communication.notices.update',  'all'),
        ('security_supervisor', 'communication.notices.delete',  'all'),
        ('security_supervisor', 'communication.polls.read',      'all'),
        ('security_supervisor', 'communication.documents.read',  'all'),
        ('facility_manager',    'communication.notices.create',  'all'),
        ('facility_manager',    'communication.notices.read',    'all'),
        ('facility_manager',    'communication.notices.update',  'all'),
        ('facility_manager',    'communication.notices.delete',  'all'),
        ('facility_manager',    'communication.polls.read',      'all'),
        ('facility_manager',    'communication.documents.read',  'all'),
        ('owner',  'communication.notices.read',    'own_flat'),
        ('owner',  'communication.polls.read',      'own_flat'),
        ('owner',  'communication.polls.vote',      'own_flat'),
        ('owner',  'communication.documents.read',  'own_flat'),
        ('tenant', 'communication.notices.read',    'own_flat'),
        ('tenant', 'communication.polls.read',      'own_flat'),
        ('tenant', 'communication.polls.vote',      'own_flat'),
        ('tenant', 'communication.documents.read',  'own_flat'),
        ('family', 'communication.notices.read',    'own_flat'),
        ('family', 'communication.polls.read',      'own_flat'),
        ('family', 'communication.polls.vote',      'own_flat'),
        ('family', 'communication.documents.read',  'own_flat'),

        -- Facility & Utility
        ('facility_manager', 'facility_utility.assets.create',      'all'),
        ('facility_manager', 'facility_utility.assets.read',        'all'),
        ('facility_manager', 'facility_utility.assets.update',      'all'),
        ('facility_manager', 'facility_utility.assets.delete',      'all'),
        ('facility_manager', 'facility_utility.maintenance.create', 'all'),
        ('facility_manager', 'facility_utility.maintenance.read',   'all'),
        ('facility_manager', 'facility_utility.maintenance.update', 'all'),
        ('facility_manager', 'facility_utility.meters.create',      'all'),
        ('facility_manager', 'facility_utility.meters.read',        'all'),
        ('facility_manager', 'facility_utility.meters.update',      'all'),
        ('facility_manager', 'facility_utility.meters.delete',      'all'),
        ('facility_manager', 'facility_utility.readings.create',    'all'),
        ('facility_manager', 'facility_utility.readings.read',      'all'),
        ('facility_manager', 'facility_utility.readings.update',    'all'),
        ('facility_manager', 'facility_utility.tariffs.read',       'all'),
        ('facility_manager', 'facility_utility.tariffs.update',     'all'),
        ('owner',  'facility_utility.meters.read',    'own_flat'),
        ('owner',  'facility_utility.readings.read',  'own_flat'),
        ('owner',  'facility_utility.tariffs.read',   'own_flat'),
        ('tenant', 'facility_utility.meters.read',    'own_flat'),
        ('tenant', 'facility_utility.readings.read',  'own_flat'),
        ('tenant', 'facility_utility.tariffs.read',   'own_flat'),

        -- Reports & Analytics: accountant (society admin has everything)
        ('accountant', 'reports_analytics.reports.read',     'all'),
        ('accountant', 'reports_analytics.reports.export',   'all'),
        ('accountant', 'reports_analytics.schedules.create', 'all'),
        ('accountant', 'reports_analytics.schedules.read',   'all'),
        ('accountant', 'reports_analytics.schedules.update', 'all'),
        ('accountant', 'reports_analytics.schedules.delete', 'all')
       ) AS g (role_code, permission_code, scope)
  JOIN app.roles r ON r.society_id IS NULL AND r.code = g.role_code
ON CONFLICT DO NOTHING;


-- -----------------------------------------------------------------------------
-- Suggested modules per role (copied into an apartment when it switches a module on).
-- Society admins always see every switched-on module, so they are not listed.
-- These are starting suggestions for the client to confirm (DB.md D12).
-- -----------------------------------------------------------------------------
INSERT INTO app.role_module_defaults (role_code, module_code)
SELECT g.role_code, g.module_code
  FROM (VALUES
        ('accountant',          'resident_flat'),
        ('accountant',          'accounting_finance'),
        ('accountant',          'reports_analytics'),
        ('accountant',          'communication'),

        ('security_supervisor', 'resident_flat'),
        ('security_supervisor', 'visitor_gate'),
        ('security_supervisor', 'vendor_help'),
        ('security_supervisor', 'vehicle_parking'),
        ('security_supervisor', 'communication'),

        ('guard',               'resident_flat'),
        ('guard',               'visitor_gate'),
        ('guard',               'vendor_help'),
        ('guard',               'vehicle_parking'),

        ('facility_manager',    'resident_flat'),
        ('facility_manager',    'maintenance_helpdesk'),
        ('facility_manager',    'vendor_help'),
        ('facility_manager',    'facility_utility'),
        ('facility_manager',    'communication'),
        ('facility_manager',    'amenities_booking'),

        ('owner',  'resident_flat'),        ('tenant', 'resident_flat'),        ('family', 'resident_flat'),
        ('owner',  'visitor_gate'),         ('tenant', 'visitor_gate'),         ('family', 'visitor_gate'),
        ('owner',  'maintenance_helpdesk'), ('tenant', 'maintenance_helpdesk'), ('family', 'maintenance_helpdesk'),
        ('owner',  'amenities_booking'),    ('tenant', 'amenities_booking'),    ('family', 'amenities_booking'),
        ('owner',  'communication'),        ('tenant', 'communication'),        ('family', 'communication'),
        ('owner',  'vendor_help'),          ('tenant', 'vendor_help'),
        ('owner',  'accounting_finance'),   ('tenant', 'accounting_finance'),
        ('owner',  'vehicle_parking'),      ('tenant', 'vehicle_parking'),
        ('owner',  'facility_utility'),     ('tenant', 'facility_utility')
       ) AS g (role_code, module_code)
ON CONFLICT DO NOTHING;


-- -----------------------------------------------------------------------------
-- Default SaaS subscription plans (Platform & Super Admin)
-- -----------------------------------------------------------------------------
INSERT INTO app.plans
    (code, name, max_flats, monthly_price, annual_price, per_flat_price, trial_days, included_modules) VALUES
    ('starter', 'Starter Gate & Directory', 150, 1999.00, 19990.00, 12.00, 14,
     ARRAY['resident_flat', 'visitor_gate', 'communication']),
    ('growth', 'Growth Society ERP', 1000, 4999.00, 49990.00, 18.00, 14,
     ARRAY['resident_flat', 'visitor_gate', 'accounting_finance', 'maintenance_helpdesk',
           'vendor_help', 'communication', 'reports_analytics']),
    ('enterprise', 'Enterprise Township Suite', NULL, 12999.00, 129990.00, 22.00, 30,
     ARRAY['resident_flat', 'visitor_gate', 'accounting_finance', 'maintenance_helpdesk',
           'vendor_help', 'amenities_booking', 'vehicle_parking', 'communication',
           'facility_utility', 'reports_analytics'])
ON CONFLICT (code) DO NOTHING;

COMMIT;
