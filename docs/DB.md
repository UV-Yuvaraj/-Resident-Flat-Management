# Resident & Flat Management — Database Design

**Product:** SMART GATE — Multi-Society Residential ERP Platform
**Module:** Resident & Flat Management
**Document ID:** RFM-DB
**Version:** 1.0 (Draft)
**Date:** 15 November 2026
**Status:** For review
**Related documents:** [README.md](README.md) (start here) · [BRD.md](BRD.md) · [PRD.md](PRD.md)

> This document explains the database design behind PRD §7. The runnable definitions are in [db/](../db/): [platform.sql](../db/platform.sql), [tenant/schema.sql](../db/tenant/schema.sql) and [provision_apartment.sql](../db/provision_apartment.sql). The database is PostgreSQL 15 or later. If this document and the SQL disagree, fix whichever is wrong in the same pull request.

In this document **apartment** and **society** mean the same thing: one residential complex on the platform.

---

## Contents

- [1. Layout: one schema per apartment](#1-layout-one-schema-per-apartment)
- [2. Design principles](#2-design-principles)
- [3. Database roles and isolation](#3-database-roles-and-isolation)
- [4. What the super admin creates](#4-what-the-super-admin-creates)
- [4a. Modules and access control](#4a-modules-and-access-control)
- [5. Platform tables](#5-platform-tables)
- [6. Apartment tables](#6-apartment-tables)
- [7. Status values](#7-status-values)
- [8. How business rules are enforced](#8-how-business-rules-are-enforced)
- [9. What the application must still do](#9-what-the-application-must-still-do)
- [10. Changing the schema for every apartment](#10-changing-the-schema-for-every-apartment)
- [11. Trade-offs of this layout](#11-trade-offs-of-this-layout)
- [12. Design decisions to confirm](#12-design-decisions-to-confirm)
- [13. Setting up a database](#13-setting-up-a-database)

---

## 1. Layout: one schema per apartment

One PostgreSQL database holds:

| Schema | Created | Contains |
| --- | --- | --- |
| `platform` | Once, by `db/platform.sql` | Logins and profiles (super admins, staff, residents), apartment profiles, plans, who may enter which apartment, platform audit log |
| `extensions` | Once | Shared extensions (`citext`) |
| `apt_<code>` | Once per apartment, when the super admin creates it | Blocks, floors, flats, residents, flat links, join requests, imports, settings, the apartment's audit log |

```mermaid
flowchart LR
    subgraph DB["PostgreSQL database: smartgate"]
        subgraph P["platform"]
            users
            societies["societies (apartment profiles)"]
            memberships
            plans
            paudit["audit_logs"]
        end
        subgraph A1["apt_green_park"]
            a1["blocks · floors · flats<br/>residents · flat_residents<br/>resident_requests · imports<br/>settings · audit_logs"]
        end
        subgraph A2["apt_lake_view"]
            a2["same tables,<br/>different data"]
        end
    end
    societies -- "schema_name" --> A1
    societies -- "schema_name" --> A2
    a1 -- "created_by → users" --> users
    a2 -- "created_by → users" --> users
```

A person has **one login** (`platform.users`, one per mobile number) even if they live in one apartment and work in another. `platform.memberships` says which apartments that login can enter and in which role.

## 2. Design principles

1. **The schema is the apartment.** Apartment tables have no `society_id` column. Every apartment has the same tables, created from one template ([db/tenant/schema.sql](../db/tenant/schema.sql)).
2. **Each apartment has its own database role** (`apt_<code>_rw`), with access only to its own schema. The API switches to that role for each request, so a query can't reach another apartment's tables even if it names them directly.
3. **The API role has no apartment access of its own.** If the code forgets to switch roles, every apartment query fails with *permission denied* instead of returning the wrong apartment's data.
4. **Nothing with history is deleted** (RULE-07). Apartment roles are never granted `DELETE`. Structure is deactivated with `is_active = false`, and a stay in a flat is closed with `status = 'moved_out'`.
5. **A stay is a row.** `flat_residents` holds one row per person, per flat, per stay, so the full history of who lived where, and when, is kept.
6. **Rules live in the database where they can.** Uniqueness, required dates, one primary contact and one tenant per flat are constraints, not just application checks.
7. **Text + CHECK instead of enum types**, so a new status can be added with a plain migration.
8. **UUID primary keys**, except the audit logs (bigint, for volume).

## 3. Database roles and isolation

| Role | Login | Can do |
| --- | --- | --- |
| Owner (migration role) | Yes, used only by migrations and provisioning | Owns every object; has `CREATEROLE` so it can create apartment roles |
| `smartgate_api` | Yes (the API's connection) | Read and write `platform` tables. `NOINHERIT`, so it reaches an apartment only after `SET ROLE` |
| `smartgate_tenant` | No | Shared by all apartment roles: read `platform.users` names and photos |
| `apt_<code>_rw` | No | `SELECT`, `INSERT`, `UPDATE` on its own schema only. No `DELETE`. No `UPDATE` on `audit_logs` |

### Every request to an apartment

```sql
BEGIN;
SET LOCAL ROLE apt_green_park_rw;                        -- only this apartment's tables are reachable
SET LOCAL search_path TO apt_green_park, extensions;     -- unqualified names resolve here
-- … the request's queries, plus its audit_logs insert …
COMMIT;
```

Before doing this, the API checks `platform.memberships` to confirm the logged-in user may enter that apartment, and reads its `schema_name` from `platform.societies`. `SET LOCAL` ends with the transaction, so a pooled connection never carries one apartment's role into the next request. This works with PgBouncer in transaction mode.

**Test for BO-6 and the PRD §14 criterion:** after `SET LOCAL ROLE apt_a_rw`, every `SELECT`, `INSERT` and `UPDATE` on `apt_b.*` must fail with *permission denied*. Running a query without `SET ROLE` must also fail.

## 4. What the super admin creates

### An apartment and its profile

1. The super admin fills in the apartment profile: name, code, registration number, address, contact, logo and plan.
2. The API inserts a `platform.societies` row with `status = 'provisioning'` and `schema_name = 'apt_' + code` (hyphens become underscores). The schema name never changes afterwards, even if the name or code is edited.
3. The provisioning step runs [db/provision_apartment.sql](../db/provision_apartment.sql) in **one transaction**:
   - `platform.prepare_apartment_schema()` creates the schema and the `apt_<code>_rw` role, and lets `smartgate_api` switch to it.
   - [db/tenant/schema.sql](../db/tenant/schema.sql) creates all apartment tables, triggers and views inside the new schema.
   - `platform.finish_apartment_schema()` grants the role access, sets `status = 'active'`, and records the migration version.
4. If any step fails, everything rolls back and the apartment stays in `provisioning`, ready to retry.
5. The API writes a `platform.audit_logs` row (`action = 'provision'`).

This takes well under a second, so the super admin can create as many apartments as they need.

### Profiles

| Profile | Stored in | Created by |
| --- | --- | --- |
| Super admin | `platform.users` with `is_super_admin = true` | Another super admin (`grant_super_admin` in the platform audit log) |
| Society admin, accountant, security supervisor, guard, or a custom staff role | `platform.users` + a `platform.memberships` row (`kind = 'staff'`, `role_id`) | Super admin. Whether a society admin may also create staff is to be confirmed (D8) |
| Resident | `platform.users` (on first OTP login) + a `residents` row in the apartment schema | Admin, import, owner invite or self sign-up. The `resident` membership is kept up to date automatically by a trigger |
| Apartment profile | `platform.societies` | Super admin |

### Login

1. The user verifies their mobile with OTP (`platform.otp_challenges`) and gets their `platform.users` row.
2. The API lists their active `platform.memberships`. If there is more than one, the app shows an apartment picker. This is also how a person who owns flats in two apartments switches between them.
3. Every following request runs through the `SET LOCAL ROLE` pattern in §3.

Super admins have no membership rows. They can open any apartment, and the API still switches into that apartment's role to do so.

## 4a. Modules and access control

The super admin controls, for each apartment, **which modules it has** and **who may do what**. All of it is data in the `platform` schema. Changing it needs no code change or deployment.

### Three layers

| Layer | Question | Who sets it | Table |
| --- | --- | --- | --- |
| 1. Apartment modules | Which modules does this apartment have? | Super admin | `society_modules` |
| 2. Module access per role | Which of those modules does each role see? | Super admin **or the apartment's admin** | `society_role_modules` |
| 3. Permissions | What may the role do inside a module it sees? | Super admin | `role_permissions`, `membership_permission_overrides` |

Each layer can only narrow the one above it:
- A role can never see a module the apartment doesn't have.
- A permission counts only inside a module the role can see.

**Example at Green Park.** The super admin switches on Resident & Flat, Visitor & Gate, Billing and Parking.
- The **society admin** sees all four, always.
- The **accountant** sees Resident & Flat and Billing.
- The **supervisor and guards** see Resident & Flat, Visitor & Gate and Parking.
- **Owners and tenants** see all four in the app; **family members** see Resident & Flat and Visitor & Gate.

If the apartment admin hides Parking from guards, guards lose the Parking menu and every Parking permission at once. Their Parking permissions remain stored, so showing the module again restores them.

### Which modules each role sees (layer 2)

- **Society-admin roles always see every module the apartment has switched on.** They have no rows in `society_role_modules`, and the database refuses to add any.
- **Every other role, staff or resident, default or custom,** sees exactly the modules listed for it in `society_role_modules` for that apartment.
- **When a module is first switched on for an apartment,** the default roles get the suggested list from `role_module_defaults` (accountant gets Billing, guards get Visitor & Gate, and so on; see [db/platform_seed.sql](../db/platform_seed.sql)). The apartment can then change its copy freely. Switching a module off and on again keeps the apartment's own list.
- **Custom roles start with no modules** until the super admin or apartment admin assigns some.
- The apartment admin's right to change this is itself a permission (`resident_flat.module_access.update`). The super admin can take it away from an apartment by removing it from that apartment's admin role or from one admin's login.
- The list is stored per **role code**. So if an apartment makes its own version of the owner role, owners keep the same module list.

### What the super admin can configure

| Setting | Table | Example |
| --- | --- | --- |
| Module on or off for an apartment | `society_modules.is_enabled` | Turn on Visitor & Gate for Green Park |
| Which roles see a module in an apartment (super admin or apartment admin) | `society_role_modules` | Accountants at Green Park see Billing and Reports only |
| Module configuration for an apartment | `society_modules.config` (JSON, checked against `modules.config_schema`) | Turn off self sign-up for Lake View |
| What a default role may do, for all apartments | `role_permissions` on a role with `society_id` NULL | Let every accountant export the directory |
| A custom role for one apartment | `roles` with `society_id` set, plus its `role_permissions` | "Night guard" or "Committee member" at Green Park |
| A resident role changed for one apartment | `roles` copy with `code = 'owner'` (or tenant / family) and that apartment's `society_id` | At Lake View, owners may not record move-outs |
| One person's access | `membership_permission_overrides`: add (`allow`) or remove (`deny`) single permissions | Give one guard permission to add residents |

### How a permission is named and scoped

A permission is `module.resource.action`, for example `resident_flat.residents.update`. The actions are `create`, `read`, `update` and `delete`, plus the module-specific `approve`, `import`, `export`, `move_out`, `transfer` and `view_full`. **`delete` always means deactivate or remove from a flat** (RULE-07).

Each grant has a **scope**:

| Scope | Means |
| --- | --- |
| `all` | Every record in the apartment |
| `own_flat` | Only the flats where the person is an active owner, tenant or family member |
| `self` | Only the person's own profile |

### How the API decides

1. It finds the person's membership in the apartment.
2. **Menus:** the app shows only the modules in `platform.v_staff_modules` (staff), or in `platform.v_role_modules` for the person's flat roles (residents). Requests to any other module's endpoints are refused, not just hidden.
3. **Staff:** it reads `platform.v_staff_permissions`, which combines the role's permissions, any added ones and any removed ones, limited to modules the role can see.
4. **Residents:** it reads `platform.v_resident_role_permissions` for their role in the flat being accessed (owner, tenant or family), and removes any `deny` overrides. An apartment's own version of a resident role replaces the default.
5. It checks the scope against the record: for `own_flat`, the record's flat must have an active `flat_residents` row for that person.
6. Super admins are allowed everything, and every action is still audited.

The API can cache the result per person and apartment for a short time (for example 60 seconds), or clear the cache whenever a configuration table changes.

### Guardrails the configuration can't break

These are enforced by triggers, so neither the portal nor a direct database change can bypass them:

| Guardrail | Rule |
| --- | --- |
| Guards and supervisors can never get `residents.view_full` | RULE-09 |
| Only society-admin-based roles can `approve` join requests | RULE-05 |
| Resident roles can't have scope `all`; residents see only their own flat or themselves | BR-13 |
| Residents can only have permissions removed, not added, per person | BR-13 |
| A custom role keeps its built-in base (`base_code`), so a custom guard role is still checked as a guard | RULE-09 |
| The core module (Resident & Flat) can't be switched off; a module can't be on while a module it needs is off | Module dependencies |
| A role can only be given a module the apartment has switched on; society-admin roles always see every switched-on module | Layer 2 stays inside layer 1 |
| An apartment's own staff roles can't reuse a default role's code | Keeps module lists and guardrails unambiguous |
| A staff login can only use a role from its own apartment, or a default role | BR-12 |

Each permission's `allowed_base_codes` lists which built-in roles may hold it, and `guardrail_reason` is the message the portal shows when a grant is refused.

### The starting point

[db/platform_seed.sql](../db/platform_seed.sql) loads the 10 modules from PRD §1, the 8 default roles, and 145 permissions with 259 default grants (plus everything for the society admin):

| Module | Permissions | Design |
| --- | --- | --- |
| Resident & Flat | 22 | Grants reproduce the PRD §8 permissions table exactly; [docs/modules/resident-flat.md](modules/resident-flat.md) |
| Visitor & Gate | 15 | [docs/modules/visitor-gate.md](modules/visitor-gate.md) |
| Accounting & Finance | 19 | [docs/modules/accounting-finance.md](modules/accounting-finance.md) |
| Maintenance & Helpdesk | 13 | [docs/modules/maintenance-helpdesk.md](modules/maintenance-helpdesk.md) |
| Vendor & Domestic Help | 16 | [docs/modules/vendor-help.md](modules/vendor-help.md) |
| Amenities & Facility Booking | 10 | [docs/modules/amenities-booking.md](modules/amenities-booking.md) |
| Vehicle & Parking | 16 | [docs/modules/vehicle-parking.md](modules/vehicle-parking.md) |
| Communication | 12 | [docs/modules/communication.md](modules/communication.md) |
| Facility & Utility | 16 | [docs/modules/facility-utility.md](modules/facility-utility.md) |
| Reports & Analytics | 6 | [docs/modules/reports-analytics.md](modules/reports-analytics.md) |

Every new apartment starts with the core module switched on and these defaults.

### What the database role still does

All staff and residents of an apartment share its database role (`apt_<code>_rw`). The permissions above are checked by the API on every request. The database guarantees **apartment isolation** and the **guardrails**; the API applies **who may do what** within an apartment.

## 5. Platform tables

| Table | Purpose | Key columns and constraints |
| --- | --- | --- |
| `users` | One login and profile per person | `full_name`, `mobile` unique, `email` unique when present, `photo_url`, `password_hash` (portal only), `is_super_admin`, `status` |
| `otp_challenges` | OTP codes (PRD §11) | `code_hash` (never the plain code), `attempts` ≤ 3, `expires_at` |
| `user_devices` | FCM push tokens | `fcm_token` unique |
| `plans` | Subscription plans | `code`, `max_flats` (NULL = unlimited) |
| `societies` | Apartment profile | `code` (e.g. `green-park`), `name`, `registration_number`, address, contact, `logo_url`, `plan_id`, `plan_valid_until`, `schema_name`, `schema_version`, `status` |
| `modules` | Product modules (Resident & Flat, Visitor & Gate, …) | `code`, `is_core`, `config_schema`, `default_config` |
| `module_dependencies` | Which modules need which | (module, requires) |
| `society_modules` | Modules switched on for each apartment, and their configuration | `is_enabled`, `config` (JSON) |
| `permissions` | Every action that can be allowed | `code` = module.resource.action, `allowed_base_codes` guardrail |
| `roles` | Default roles (no apartment) and per-apartment roles | `kind` (staff / resident), `base_code`, `is_system` |
| `role_permissions` | What each role may do | `scope`: all, own_flat, self |
| `society_role_modules` | Which switched-on modules each role sees, per apartment | (apartment, role code, module) |
| `role_module_defaults` | Suggested module list for each default role | copied when a module is first switched on |
| `memberships` | Who may enter which apartment, as what | `kind` (staff / resident); `role_id` for staff |
| `membership_permission_overrides` | Per-person additions and removals | `effect` (allow / deny), `scope`, `reason` |
| `tenant_migrations` | Which template versions each apartment has | (society, version) |
| `audit_logs` | Platform changes: apartments, logins, roles, super admins | append-only |

## 6. Apartment tables

Created in every `apt_<code>` schema. Standard columns unless noted: `id`, `created_at`, `updated_at`, `created_by`, `updated_by`, where the last two reference `platform.users`.

| Table | Purpose | Key columns and constraints |
| --- | --- | --- |
| `settings` | This apartment's choices (exactly one row) | `family_auto_approve`, `default_billing_party`, `tenant_id_proof_required`, `sms_invite_on_import`, `lease_reminder_days` |
| `flat_types` | Configurable types (FR-05) | unique name |
| `blocks` | Towers or wings | name unique (RULE-01), `floor_count`, `basement_count` |
| `floors` | Floors of a block | `level` (B2 = −2, G = 0, 1, 2 …) for sorting, `label` for display |
| `flats` | Units | `flat_number` unique per block (RULE-01), `area_sqft`, `occupancy_status`, `occupancy_overridden`, `billing_party` (NULL = settings default); the floor must belong to the same block |
| `residents` | A person in this apartment | `user_id` → `platform.users`; `mobile` unique when present (RULE-02), optional for family members with no phone; ID proof; emergency contact; `status`; `anonymised_at` |
| `flat_residents` | A person's stay in a flat | `role` (owner / tenant / family), `household` (owner / tenant), `relationship`, `lives_here`, `is_primary`, `source`, `move_in_date`, `lease_end_date`, `move_out_date`, `status` |
| `resident_requests` | Approvals queue (FR-33 – FR-38) | `requested_role`, `source`, `status`, `decision_reason`, `info_request_note`, `reviewed_by`, `flat_resident_id` set on approval |
| `import_jobs` | One upload (FR-30) | ≤ 5 MB, ≤ 5,000 rows, counts, `status` |
| `import_job_rows` | Parsed rows kept between preview and confirm | `row_number`, `data` (jsonb), `outcome` |
| `import_job_issues` | Preview and error report (FR-26, FR-29) | `row_number`, `column_name`, `severity`, `message` |
| `audit_logs` | Every change in this apartment (FR-47) | `entity`, `entity_id`, `action`, `actor_user_id`, `old_value` / `new_value`; append-only |

**Why `household`?** A family member belongs either to the owner's household or the tenant's. When a tenant moves out, the application closes the tenant household (FR-39) and leaves the owner's family alone.

**Why `lives_here`?** A landlord (persona *Arjun*) is an active owner of a rented flat but doesn't live there. Occupancy and the guard directory use this flag.

**Views:** `v_current_flat_residents` (active people per flat), `v_guard_directory` (name, flat, photo, masked mobile; RULE-09, FR-46) and `v_occupancy_summary` (PRD §13).

## 7. Status values

| Column | Values |
| --- | --- |
| `platform.societies.status` | provisioning, active, suspended, closed |
| `platform.users.status` | active, disabled |
| `flats.occupancy_status` | vacant, owner_occupied, rented, locked |
| `residents.status` | pending, active, rejected, inactive |
| `flat_residents.status` | active, inactive, moved_out |
| `resident_requests.status` | pending, info_requested, approved, rejected, cancelled |
| `import_jobs.status` | validating, validated, importing, completed, cancelled, failed |

PRD §6.5's *Moved out* is per flat, so it lives on `flat_residents`: a person can move out of one flat and stay active in another.

## 8. How business rules are enforced

| Rule | How the database enforces it |
| --- | --- |
| BR-12 Apartment data isolation | Separate schema per apartment + per-apartment role; the API role has no apartment access without `SET ROLE` |
| RULE-01 Unique block per apartment, flat per block | Unique indexes on `lower(name)` and `(block_id, lower(flat_number))` |
| RULE-02 Mobile identifies one person per apartment | Unique index on `residents.mobile` where present |
| RULE-03 One primary contact per occupied flat | Unique index: at most one active primary per flat. *At least one* is checked by the application |
| RULE-04 One active tenant household per flat | Unique index: at most one active tenant per flat |
| RULE-05 Only admins approve | Application role check; `resident_requests.reviewed_by` records who |
| RULE-06 Tenant needs move-in date | CHECK on `flat_residents` and `resident_requests` |
| RULE-07 No deletes of records with history | Apartment roles have no `DELETE` privilege; audit logs refuse deletes even from the owner |
| RULE-08 Moved-out loses access | Access to a flat comes only from active `flat_residents` rows |
| RULE-09 Guards see name, flat, photo; mobile masked | Guard screens read `v_guard_directory` only |
| RULE-10 Admin and import records are active at once | Application sets `status = 'active'` and `source = 'admin'` or `'import'` |
| FR-06 Automatic occupancy | Trigger recalculates `occupancy_status` when links change, unless `occupancy_overridden` |
| FR-36 Rejection needs a reason | CHECK: rejected ⇒ `decision_reason` present |
| FR-47 Audit trail | Append-only `audit_logs` in each apartment and in `platform` |
| FR-45 Role-based access | Permissions, roles and overrides in `platform`; guardrail triggers refuse grants that break RULE-05, RULE-09 or BR-13; the API checks on every action (§4a) |

## 9. What the application must still do

1. Check `platform.memberships` (or `is_super_admin`) before switching into an apartment's role, and check the action's permission and scope (§4a) before running it. Refuse requests to a module the apartment hasn't enabled.

   Validate `society_modules.config` against the module's `config_schema` before saving it, and write a platform `audit_logs` row for every module, role, permission and override change.
2. Keep **exactly one** primary contact while a flat is occupied, and reassign it on move-out (FR-11, FR-41).
3. On tenant move-out, close the tenant **and every `household = 'tenant'` family link** in the same transaction (FR-39).
4. On ownership transfer, close the old owner household and add the new owner links in one transaction (FR-40).
5. Write an `audit_logs` row in the **same transaction** as every change.
6. Create the `flat_residents` link and set `resident_requests.flat_resident_id` when approving.
7. Link `residents.user_id` on the first OTP login with a matching mobile. On a mobile change (FR-23), update `platform.users.mobile` and the matching `residents.mobile` in each of that user's apartments.
8. Set `residents.status` to `inactive` when a person has moved out of every flat, so their `resident` membership closes.
9. Encrypt `id_proof_number`, and store only the **last 4 digits of an Aadhaar number** (the Aadhaar Act restricts storing full numbers).
10. Enforce the plan's `max_flats` when flats are created or imported.
11. Use `v_guard_directory` for guard and supervisor screens. All staff in an apartment share its database role, so this rule is enforced in the API.

## 10. Changing the schema for every apartment

Apartment changes are numbered **tenant migrations**. Migration 1 is `db/tenant/schema.sql` (Resident & Flat). Each module adds its tables in its own file in `db/tenant/migrations/`:

| Version | File | Module |
| --- | --- | --- |
| 1 | `db/tenant/schema.sql` | Resident & Flat Management |
| 2 | `db/tenant/migrations/0002_visitor_gate.sql` | Visitor & Gate Management |
| 3 | `db/tenant/migrations/0003_accounting_finance.sql` | Accounting & Finance (also adds the shared document numbering) |
| 4 | `db/tenant/migrations/0004_maintenance_helpdesk.sql` | Maintenance & Helpdesk |
| 5 | `db/tenant/migrations/0005_vendor_help.sql` | Vendor & Domestic Help |
| 6 | `db/tenant/migrations/0006_amenities_booking.sql` | Amenities & Facility Booking |
| 7 | `db/tenant/migrations/0007_vehicle_parking.sql` | Vehicle & Parking |
| 8 | `db/tenant/migrations/0008_communication.sql` | Communication (also the notification centre every module uses) |
| 9 | `db/tenant/migrations/0009_facility_utility.sql` | Facility & Utility |
| 10 | `db/tenant/migrations/0010_reports_analytics.sql` | Reports & Analytics (reads every module) |

Together they create 64 tables in each apartment schema. Later migrations may reference earlier ones (for example, amenity fees link to `bills`), never the other way round.

Every migration starts by checking that `search_path` points at an apartment schema, so it can't run in the wrong place by accident.

A migration runner (part of the backend) does, for each apartment in `platform.societies` whose `schema_version` is behind:

```sql
BEGIN;
SET LOCAL search_path TO apt_<code>, extensions;
-- run the migration file
-- grant the apartment role access to any new tables
UPDATE platform.societies SET schema_version = <n> WHERE schema_name = 'apt_<code>';
INSERT INTO platform.tenant_migrations (society_id, version) VALUES (<id>, <n>);
COMMIT;
```

Each apartment upgrades in its own transaction. A failure stops at that apartment and leaves the rest untouched. The API must work with both the old and new version while a rollout is in progress.

**New apartments run every migration in order** in their provisioning transaction, so they always end up at the latest version. When you add a migration:
1. Add the file to the list in `db/provision_apartment.sql`.
2. Update the version number that file passes to `finish_apartment_schema`.
3. Let the runner upgrade the existing apartments.

Never edit a migration that has already run anywhere; add a new one instead. `schema.sql` is migration 1 and follows the same rule.

Platform changes are ordinary migrations in `db/platform/migrations/`.

## 11. Trade-offs of this layout

| Benefit | Cost and how we handle it |
| --- | --- |
| Strong isolation: the database refuses cross-apartment access | Every migration runs once per apartment. Handled by the runner in §10 |
| Back up, restore, export or delete one apartment on its own (`pg_dump -n apt_<code>`) | Platform-wide reports (super admin dashboard) must combine data from many schemas. Use a nightly job that writes counts into a platform reporting table, rather than live queries across every schema |
| No `society_id` in every query and index | Roles are shared by every database in the PostgreSQL cluster, so dev, test and production need separate clusters or different role prefixes |
| One database and one connection pool | Comfortable up to a few thousand apartments per database. Beyond that, move groups of apartments to a second database; the `societies` row would then also hold the database name |

## 12. Design decisions to confirm

These choices answer points left open by the BRD and PRD. They need Product Owner and client agreement:

| # | Decision taken | Why | Affects |
| --- | --- | --- | --- |
| D1 | `residents.mobile` is optional, for family members with no phone | Children and elderly parents can't otherwise be recorded; BRD Assumption 1 says everyone has a mobile | RULE-02, PRD §9 |
| D2 | One person in many flats = one `residents` row, many `flat_residents` rows. The importer groups rows by mobile, so the same mobile on different flats is **not** a duplicate error | PRD §9 currently flags this as an error, which breaks BR-04 | PRD §9 |
| D3 | RULE-04 is enforced as one active **tenant** per flat; co-tenants are recorded as family in the tenant household | Simplest reading of "one tenant household" | RULE-04 |
| D4 | A DPDP erasure request **anonymises** a resident (personal fields cleared, `anonymised_at` set) instead of deleting the row; audit values are redacted by a controlled job | Reconciles RULE-07 (keep history) with the DPDP Act | BRD §8, PRD §11, PRD §16 Q7 |
| D5 | `settings` defaults: family auto-approve **on**, billing party **owner**, tenant ID proof **optional**, SMS invite on import **off** | Placeholders for PRD §16 Q1, Q2, Q3, Q6; changeable per apartment | PRD §16 |
| D6 | A **guard** role exists alongside security supervisor | RULE-09 and FR-46 mention guards; PRD §8 had no guard column | PRD §8 |
| D7 | Staff and super admins may log in to the portal with a password; residents use OTP only | PRD §11 mentions hashed passwords but no flow used them | PRD §11 |
| D8 | Only the super admin creates staff logins until confirmed whether a society admin may also do so | The request was for the super admin to create all profiles | PRD §8 |
| D9 | One schema per apartment inside one database (chosen 15-11-2026) | Stronger isolation than shared tables, one connection pool | This whole document |
| D10 | The super admin configures modules, roles, permissions and per-person overrides. The apartment's admin may also choose **which modules each role sees** (requested 15-11-2026), but can't change permissions inside a module until confirmed | Keeps one owner of access policy while letting each apartment arrange its staff | PRD §8 |
| D12 | Suggested module lists: accountant (Resident & Flat, Billing, Reports, Communication); supervisor (Resident & Flat, Visitor & Gate, Vendor & Help, Parking, Communication); guard (Resident & Flat, Visitor & Gate, Vendor & Help, Parking); owner and tenant (all resident-facing modules); family (Resident & Flat, Visitor & Gate, Helpdesk, Amenities, Communication) | A starting point; each apartment can change its copy | `db/platform_seed.sql` |
| D11 | Modules and permissions are switched on for the whole apartment; every apartment table exists whether or not its module is on. Switching a module off hides it but keeps its data | Avoids dropping and recreating tables, so turning a module back on loses nothing | §4a |
| D13 | An eighth default staff role, **Facility Manager**, works helpdesk complaints. It sees Resident & Flat, Helpdesk, Vendor & Help, Facility & Utility and Communication by default | No existing role fits the person who assigns and fixes complaints | `db/platform_seed.sql`, docs/modules/maintenance-helpdesk.md |
| D14 | Apartment `audit_logs.action` checks the name format instead of a fixed list, so each module can add actions (`check_in`, `issue`, `assign` …) without changing migration 1 | A fixed list would need every module to rewrite it | `db/tenant/schema.sql` |
| D15 | All modules except Resident & Flat are drafts without client requirements. Each module document ends with its own assumptions (VG-, AF-, MH-, VH-, AB-, VP-, CM-, FU-, RA-) | No BRD or PRD exists for these modules yet | docs/modules/ |
| D16 | For society-wide things (amenities, notices, vendors, tariffs, categories), a resident's `own_flat` scope means "what is offered to my flat", since residents can never have scope `all` | Keeps the BR-13 guardrail without a separate scope | §4a, `db/platform_seed.sql` |
| D17 | The notification centre (`notifications`, `notification_preferences`) is created by the Communication migration but used by every module, whether or not Communication is switched on | One place to queue and read every message | migration 8 |
| D18 | The API sets `TimeZone = 'Asia/Kolkata'` (or the apartment's zone) for every request, because amenity opening hours and "today" figures depend on it | Timestamps are stored with time zone; local times need one fixed zone | migrations 6, 10 |

## 13. Setting up a database

```bash
# once per environment (as the owner role, which needs CREATEROLE)
createdb smartgate
psql -d smartgate -v ON_ERROR_STOP=1 -f db/platform.sql
psql -d smartgate -v ON_ERROR_STOP=1 -f db/platform_seed.sql            # modules, permissions, default roles
psql -d smartgate -c "ALTER ROLE smartgate_api LOGIN PASSWORD '…'"     # ops, never committed

# for each new apartment, after the API has inserted its platform.societies row
psql -d smartgate -v ON_ERROR_STOP=1 -v apt_schema=apt_green_park -f db/provision_apartment.sql
```

Each file runs in one transaction, so it either applies completely or not at all.

At scale, consider monthly partitioning of each `audit_logs` table by `created_at`. It is the fastest-growing table and must be kept for at least 3 years.

---

## Document History

| Version | Date | Author | Change |
| --- | --- | --- | --- |
| 1.0 | 15-11-2026 | Product team | First draft: schema-per-apartment layout, platform and apartment tables, provisioning, roles, modules and configurable permissions |
