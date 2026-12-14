# Resident & Flat Management — Database Design

**Product:** SMART GATE — Multi-Society Residential ERP Platform
**Module:** Resident & Flat Management
**Document ID:** RFM-DB
**Version:** 1.1 (Draft)
**Date:** 22 November 2026
**Status:** For review
**Related documents:** [README.md](README.md) (start here) · [BRD.md](BRD.md) · [PRD.md](PRD.md) · [DATABASE.md](DATABASE.md) (every module and table)

> This document explains the database design behind PRD §7. The runnable definitions are in [db/](../db/): the numbered files in [db/migrations/](../db/migrations/), the reference data in [db/seed.sql](../db/seed.sql), and [db/setup.sql](../db/setup.sql), which runs them all. The database is PostgreSQL 15 or later. If this document and the SQL disagree, fix whichever is wrong in the same pull request.

In this document **apartment** and **society** mean the same thing: one residential complex on the platform.

---

## Contents

- [1. Layout: one schema for every apartment](#1-layout-one-schema-for-every-apartment)
- [2. Design principles](#2-design-principles)
- [3. Database roles and isolation](#3-database-roles-and-isolation)
- [4. What the super admin creates](#4-what-the-super-admin-creates)
- [4a. Modules and access control](#4a-modules-and-access-control)
- [5. Platform tables](#5-platform-tables)
- [6. Apartment tables](#6-apartment-tables)
- [7. Status values](#7-status-values)
- [8. How business rules are enforced](#8-how-business-rules-are-enforced)
- [9. What the application must still do](#9-what-the-application-must-still-do)
- [10. Changing the schema](#10-changing-the-schema)
- [11. Trade-offs of this layout](#11-trade-offs-of-this-layout)
- [12. Design decisions to confirm](#12-design-decisions-to-confirm)
- [13. Setting up a database](#13-setting-up-a-database)

---

## 1. Layout: one schema for every apartment

One PostgreSQL database holds one schema, `app`, with two kinds of table:

| Kind | Examples | Key |
| --- | --- | --- |
| **Platform tables** | Logins and profiles (super admins, staff, residents), apartment profiles, plans, modules, roles, permissions, who may enter which apartment, the platform audit log | Shared by the whole platform |
| **Apartment tables** | Blocks, floors, flats, residents, flat links, join requests, imports, settings, the apartment audit log, and every module's tables | Every row has `society_id`; row-level security shows a request only its own apartment's rows |

```mermaid
flowchart LR
    subgraph DB["PostgreSQL database: smartgate · schema app"]
        subgraph P["platform tables"]
            users
            societies["societies (apartment profiles)"]
            memberships
            plans
            paudit["platform_audit_logs"]
        end
        subgraph A["apartment tables (society_id + row-level security)"]
            a1["blocks · floors · flats<br/>residents · flat_residents<br/>resident_requests · imports<br/>settings · audit_logs · …"]
        end
    end
    a1 -- "society_id → societies" --> societies
    a1 -- "created_by → users" --> users
```

A person has **one login** (`users`, one per mobile number) even if they live in one apartment and work in another. `memberships` says which apartments that login can enter and in which role.

## 2. Design principles

1. **Every apartment row carries its apartment.** Each apartment table has a `society_id` column. It defaults to the apartment the current transaction works in, so the API rarely has to set it.
2. **The database isolates apartments.** Every apartment table has row-level security and the same `society_isolation` policy: a query sees, inserts and updates only rows whose `society_id` matches the transaction's `app.society_id` setting. A query can't reach another apartment's rows even if it names their ids.
3. **No apartment selected means an error.** If the API forgets to set `app.society_id`, every query on an apartment table fails, instead of returning the wrong apartment's data or none.
4. **Links can't cross apartments.** References between apartment tables are composite foreign keys `(society_id, x_id)`, so a visit can't point at another apartment's flat, even with a known id.
5. **Nothing with history is deleted** (RULE-07). The API role is never granted `DELETE` on apartment tables. Structure is deactivated with `is_active = false`, and a stay in a flat is closed with `status = 'moved_out'`.
6. **A stay is a row.** `flat_residents` holds one row per person, per flat, per stay, so the full history of who lived where, and when, is kept.
7. **Rules live in the database where they can.** Uniqueness, required dates, one primary contact and one tenant per flat are constraints, not just application checks. Unique rules are per apartment, so their indexes start with `society_id`.
8. **Text + CHECK instead of enum types**, so a new status can be added with a plain migration.
9. **UUID primary keys**, except high-volume logs (bigint).

## 3. Database roles and isolation

| Role | Login | Can do |
| --- | --- | --- |
| Owner (migration role) | Yes, used only by migrations and controlled maintenance | Owns every object. Table owners **bypass row-level security**, so the API must never connect as this role |
| `smartgate_api` | Yes (the API's connection) | `SELECT`, `INSERT`, `UPDATE` on `app` tables, limited by row-level security on apartment tables. No `DELETE` on apartment tables; no `UPDATE` on either audit log |

### Every request to an apartment

```sql
BEGIN;
SELECT set_config('app.society_id', '<society uuid>', true);   -- only this apartment's rows are visible
-- … the request's queries, plus its audit_logs insert …
COMMIT;
```

Before doing this, the API checks `memberships` to confirm the logged-in user may enter that apartment. The third argument `true` makes the setting last only until the end of the transaction, so a pooled connection never carries one apartment into the next request. This works with PgBouncer in transaction mode. The role's `search_path` is set to `app`, so queries need no schema prefix.

Requests that aren't inside one apartment (login, the apartment picker, super admin screens) don't set `app.society_id`. They use the platform tables only; any query they make on an apartment table fails.

### How it is built

- `current_society_id()` reads `app.society_id` and raises an error when it is not set.
- `enable_society_isolation(table)` turns on row-level security for a table and adds the policy `society_id = current_society_id()` for reads and writes. Every migration calls it for each apartment table it creates.
- `check_society_isolation()` runs at the end of every migration and fails it if any table with a `society_id` column (other than the platform tables `society_modules`, `roles`, `society_role_modules`, `memberships`, `platform_audit_logs`) has no policy, or if any view is not `security_invoker`.
- **Views run with the caller's rights** (`WITH (security_invoker = true)`), so row-level security applies inside them. The one exception is `v_platform_daily_metrics`: it deliberately reads every apartment's headline numbers for the super admin dashboard, is read-only, and the API uses it only on super admin screens. Any future cross-apartment view must be named `v_platform_*`.

**Test for BO-6 and the PRD §14 criterion:** with `app.society_id` set to apartment A, every `SELECT` of apartment B's rows returns nothing, and every `INSERT` or `UPDATE` that writes B's `society_id` or references one of B's rows fails. Running an apartment query without setting `app.society_id` must also fail.

## 4. What the super admin creates

### An apartment and its profile

1. The super admin fills in the apartment profile: name, code, registration number, address, contact, logo and plan.
2. The API inserts a `societies` row. That single `INSERT` creates the apartment: triggers added by each migration create its default rows in the same transaction:
   - core modules switched on (migration 0), with the default roles' module lists;
   - `settings` (migration 1);
   - a *Main gate* (migration 2);
   - `finance_settings` (migration 3);
   - `helpdesk_settings` and the starting ticket categories (migration 4).
3. The API writes a `platform_audit_logs` row (`action = 'create'`, `entity = 'society'`).

If anything fails, the whole insert rolls back. Nothing else has to be created or provisioned, so the super admin can create as many apartments as they need.

The triggers call each module's `init_society_<module>(society_id)` function through `society_init_trigger`, which runs as the owner. That is why the API can create an apartment without first being inside it, and why the init functions can't be called by the API directly.

### Profiles

| Profile | Stored in | Created by |
| --- | --- | --- |
| Super admin | `users` with `is_super_admin = true` | Another super admin (`grant_super_admin` in the platform audit log) |
| Society admin, accountant, security supervisor, guard, or a custom staff role | `users` + a `memberships` row (`kind = 'staff'`, `role_id`) | Super admin. Whether a society admin may also create staff is to be confirmed (D8) |
| Resident | `users` (on first OTP login) + a `residents` row for the apartment | Admin, import, owner invite or self sign-up. The `resident` membership is kept up to date automatically by a trigger |
| Apartment profile | `societies` | Super admin |

### Login

1. The user verifies their mobile with OTP (`otp_challenges`) and gets their `users` row.
2. The API lists their active `memberships`. If there is more than one, the app shows an apartment picker. This is also how a person who owns flats in two apartments switches between them.
3. Every following request runs through the `set_config` pattern in §3.

Super admins have no membership rows. They can open any apartment, and the API still sets `app.society_id` to that apartment to do so.

## 4a. Modules and access control

The super admin controls, for each apartment, **which modules it has** and **who may do what**. All of it is data in the platform tables. Changing it needs no code change or deployment.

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
- **When a module is first switched on for an apartment,** the default roles get the suggested list from `role_module_defaults` (accountant gets Billing, guards get Visitor & Gate, and so on; see [db/seed.sql](../db/seed.sql)). The apartment can then change its copy freely. Switching a module off and on again keeps the apartment's own list.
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
2. **Menus:** the app shows only the modules in `v_staff_modules` (staff), or in `v_role_modules` for the person's flat roles (residents). Requests to any other module's endpoints are refused, not just hidden.
3. **Staff:** it reads `v_staff_permissions`, which combines the role's permissions, any added ones and any removed ones, limited to modules the role can see.
4. **Residents:** it reads `v_resident_role_permissions` for their role in the flat being accessed (owner, tenant or family), and removes any `deny` overrides. An apartment's own version of a resident role replaces the default.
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

[db/seed.sql](../db/seed.sql) loads the 10 modules from PRD §1, the 8 default roles, and 145 permissions with 259 default grants (plus everything for the society admin):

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

### What the database still does

All staff and residents of an apartment reach it through the same database role (`smartgate_api`) and the same `app.society_id` setting. The permissions above are checked by the API on every request. The database guarantees **apartment isolation** and the **guardrails**; the API applies **who may do what** within an apartment.

## 5. Platform tables

All in schema `app`. These have no row-level security; the API filters them by apartment itself.

| Table | Purpose | Key columns and constraints |
| --- | --- | --- |
| `users` | One login and profile per person | `full_name`, `mobile` unique, `email` unique when present, `photo_url`, `password_hash` (portal only), `is_super_admin`, `status` |
| `otp_challenges` | OTP codes (PRD §11) | `code_hash` (never the plain code), `attempts` ≤ 3, `expires_at` |
| `user_devices` | FCM push tokens | `fcm_token` unique |
| `plans` | Subscription plans | `code`, `max_flats` (NULL = unlimited) |
| `societies` | Apartment profile; inserting a row creates the apartment (§4) | `code` (e.g. `green-park`), `name`, `registration_number`, address, contact, `logo_url`, `plan_id`, `plan_valid_until`, `status` |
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
| `platform_audit_logs` | Platform changes: apartments, logins, roles, super admins | append-only |
| `schema_migrations` | Which migrations have run | (version, name); owner only |

## 6. Apartment tables

Standard columns unless noted: `id`, `society_id`, `created_at`, `updated_at`, `created_by`, `updated_by`, where the last two reference `users`. Every apartment table is isolated by row-level security (§3). Each module's migration lists its own tables; Resident & Flat (migration 1) has:

| Table | Purpose | Key columns and constraints |
| --- | --- | --- |
| `settings` | This apartment's choices (one row per apartment, keyed by `society_id`) | `family_auto_approve`, `default_billing_party`, `tenant_id_proof_required`, `sms_invite_on_import`, `lease_reminder_days` |
| `flat_types` | Configurable types (FR-05) | name unique per apartment |
| `blocks` | Towers or wings | name unique per apartment (RULE-01), `floor_count`, `basement_count` |
| `floors` | Floors of a block | `level` (B2 = −2, G = 0, 1, 2 …) for sorting, `label` for display |
| `flats` | Units | `flat_number` unique per block (RULE-01), `area_sqft`, `occupancy_status`, `occupancy_overridden`, `billing_party` (NULL = settings default); the floor must belong to the same block |
| `residents` | A person in this apartment | `user_id` → `users` (at most one row per login per apartment); `mobile` unique per apartment when present (RULE-02), optional for family members with no phone; ID proof; emergency contact; `status`; `anonymised_at` |
| `flat_residents` | A person's stay in a flat | `role` (owner / tenant / family), `household` (owner / tenant), `relationship`, `lives_here`, `is_primary`, `source`, `move_in_date`, `lease_end_date`, `move_out_date`, `status` |
| `resident_requests` | Approvals queue (FR-33 – FR-38) | `requested_role`, `source`, `status`, `decision_reason`, `info_request_note`, `reviewed_by`, `flat_resident_id` set on approval |
| `import_jobs` | One upload (FR-30) | ≤ 5 MB, ≤ 5,000 rows, counts, `status` |
| `import_job_rows` | Parsed rows kept between preview and confirm | `row_number`, `data` (jsonb), `outcome` |
| `import_job_issues` | Preview and error report (FR-26, FR-29) | `row_number`, `column_name`, `severity`, `message` |
| `audit_logs` | Every change in this apartment (FR-47) | `entity`, `entity_id`, `action`, `actor_user_id`, `old_value` / `new_value`; append-only |

**Why `household`?** A family member belongs either to the owner's household or the tenant's. When a tenant moves out, the application closes the tenant household (FR-39) and leaves the owner's family alone.

**Why `lives_here`?** A landlord (persona *Arjun*) is an active owner of a rented flat but doesn't live there. Occupancy and the guard directory use this flag.

**Views:** `v_current_flat_residents` (active people per flat), `v_guard_directory` (name, flat, photo, masked mobile; RULE-09, FR-46) and `v_occupancy_summary` (PRD §13). They show the current apartment only.

## 7. Status values

| Column | Values |
| --- | --- |
| `societies.status` | active, suspended, closed |
| `users.status` | active, disabled |
| `flats.occupancy_status` | vacant, owner_occupied, rented, locked |
| `residents.status` | pending, active, rejected, inactive |
| `flat_residents.status` | active, inactive, moved_out |
| `resident_requests.status` | pending, info_requested, approved, rejected, cancelled |
| `import_jobs.status` | validating, validated, importing, completed, cancelled, failed |

PRD §6.5's *Moved out* is per flat, so it lives on `flat_residents`: a person can move out of one flat and stay active in another.

## 8. How business rules are enforced

| Rule | How the database enforces it |
| --- | --- |
| BR-12 Apartment data isolation | `society_id` on every apartment row + row-level security on every apartment table + composite foreign keys; an apartment query without `app.society_id` fails |
| RULE-01 Unique block per apartment, flat per block | Unique indexes on `(society_id, lower(name))` and `(block_id, lower(flat_number))` |
| RULE-02 Mobile identifies one person per apartment | Unique index on `residents (society_id, mobile)` where present |
| RULE-03 One primary contact per occupied flat | Unique index: at most one active primary per flat. *At least one* is checked by the application |
| RULE-04 One active tenant household per flat | Unique index: at most one active tenant per flat |
| RULE-05 Only admins approve | Application role check; `resident_requests.reviewed_by` records who |
| RULE-06 Tenant needs move-in date | CHECK on `flat_residents` and `resident_requests` |
| RULE-07 No deletes of records with history | The API role has no `DELETE` privilege on apartment tables; audit logs refuse deletes even from the owner |
| RULE-08 Moved-out loses access | Access to a flat comes only from active `flat_residents` rows |
| RULE-09 Guards see name, flat, photo; mobile masked | Guard screens read `v_guard_directory` only |
| RULE-10 Admin and import records are active at once | Application sets `status = 'active'` and `source = 'admin'` or `'import'` |
| FR-06 Automatic occupancy | Trigger recalculates `occupancy_status` when links change, unless `occupancy_overridden` |
| FR-36 Rejection needs a reason | CHECK: rejected ⇒ `decision_reason` present |
| FR-47 Audit trail | Append-only `audit_logs` (per apartment) and `platform_audit_logs` |
| FR-45 Role-based access | Permissions, roles and overrides in the platform tables; guardrail triggers refuse grants that break RULE-05, RULE-09 or BR-13; the API checks on every action (§4a) |

## 9. What the application must still do

1. Check `memberships` (or `is_super_admin`) before setting `app.society_id`, and check the action's permission and scope (§4a) before running it. Refuse requests to a module the apartment hasn't enabled.

   Validate `society_modules.config` against the module's `config_schema` before saving it, and write a `platform_audit_logs` row for every module, role, permission and override change.
2. Connect as `smartgate_api`, never as the owner: the owner bypasses row-level security.
3. Keep **exactly one** primary contact while a flat is occupied, and reassign it on move-out (FR-11, FR-41).
4. On tenant move-out, close the tenant **and every `household = 'tenant'` family link** in the same transaction (FR-39).
5. On ownership transfer, close the old owner household and add the new owner links in one transaction (FR-40).
6. Write an `audit_logs` row in the **same transaction** as every change.
7. Create the `flat_residents` link and set `resident_requests.flat_resident_id` when approving.
8. Link `residents.user_id` on the first OTP login with a matching mobile. On a mobile change (FR-23), update `users.mobile` and the matching `residents.mobile` in each of that user's apartments.
9. Set `residents.status` to `inactive` when a person has moved out of every flat, so their `resident` membership closes.
10. Encrypt `id_proof_number`, and store only the **last 4 digits of an Aadhaar number** (the Aadhaar Act restricts storing full numbers).
11. Enforce the plan's `max_flats` when flats are created or imported.
12. Use `v_guard_directory` for guard and supervisor screens. All staff share the same database role, so this rule is enforced in the API.
13. Run background jobs (notification sender, report scheduler, nightly `snapshot_daily_metrics`) **per apartment**: list the active `societies`, then set `app.society_id` for each one's batch.

## 10. Changing the schema

The schema is changed by numbered migrations in [db/migrations/](../db/migrations/). Each one runs **once** for the whole database; there is nothing to repeat per apartment.

| Version | File | Contents |
| --- | --- | --- |
| 0 | `0000_platform.sql` | Schema, roles, platform tables, the isolation helpers |
| 1 | `0001_resident_flat.sql` | Resident & Flat Management |
| 2 | `0002_visitor_gate.sql` | Visitor & Gate Management |
| 3 | `0003_accounting_finance.sql` | Accounting & Finance (also adds the shared document numbering) |
| 4 | `0004_maintenance_helpdesk.sql` | Maintenance & Helpdesk |
| 5 | `0005_vendor_help.sql` | Vendor & Domestic Help |
| 6 | `0006_amenities_booking.sql` | Amenities & Facility Booking |
| 7 | `0007_vehicle_parking.sql` | Vehicle & Parking |
| 8 | `0008_communication.sql` | Communication (also the notification centre every module uses) |
| 9 | `0009_facility_utility.sql` | Facility & Utility |
| 10 | `0010_reports_analytics.sql` | Reports & Analytics (reads every module) |
| 11 | `0011_scale_and_analytics.sql` | High-scale counters (`society_live_counters`), `outbox_events`, `hourly_metrics`, `mv_platform_daily_metrics` |
| 12 | `0012_accounting_ledger_and_saas.sql` | Double-entry bookkeeping (`ledger_accounts`, `journal_entries`, `bank_statements`) & SaaS subscriptions/invoices |

Together they create 72 apartment tables (and 20 platform tables). Later migrations may reference earlier ones (for example, amenity fees link to `bills`), never the other way round.

Each migration is one transaction and records itself in `schema_migrations`, whose primary key stops it running twice. When you add one:
1. Create the next numbered file and add it to the end of [db/setup.sql](../db/setup.sql).
2. For every new apartment table: add `society_id uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id)`, use composite foreign keys `(society_id, x_id)` to other apartment tables (and `UNIQUE (society_id, id)` on any table others will reference), start unique indexes with `society_id`, and call `enable_society_isolation` for it.
3. Create every view `WITH (security_invoker = true)`.
4. If new apartments need default rows, add an `init_society_<module>` function and a `societies_init_NN_<module>` trigger, and run the function for the apartments that already exist (see migration 4).
5. End with `SELECT check_society_isolation();`; it fails the migration if step 2 or 3 was missed.

Never edit a migration that has already run anywhere; add a new one instead.

## 11. Trade-offs of this layout

| Benefit | Cost and how we handle it |
| --- | --- |
| Each migration runs once, for every apartment at the same moment | Isolation depends on row-level security and on the API never connecting as the owner. The policy, the error when no apartment is set, composite foreign keys and `check_society_isolation()` keep a missing filter from leaking data |
| Creating an apartment is one `INSERT`: no schema, role or provisioning step | Every apartment index carries `society_id`; unique rules and busy indexes start with it |
| Platform-wide reports read live data through `v_platform_*` views; no nightly copy into a platform table | Those views bypass isolation by design, so they are read-only, named `v_platform_*`, and used only on super admin screens |
| One schema, one set of roles: dev, test and production can share a PostgreSQL cluster as separate databases | Back up, restore, export or delete one apartment by `society_id` (for example `COPY (SELECT … WHERE society_id = …)`), not with a single `pg_dump -n` |
| Comfortable well beyond a few thousand apartments in one database; scales to **10M+ users** on one logical database via Read Replicas, Redis caching, and Citus co-location if needed | The largest tables (`audit_logs`, `visits`, `notifications`, `vehicle_movements`, `helper_attendance`, `ticket_events`, `meter_readings`) are partitioned monthly by date; reads/reports route to Read Replicas and hot lookups use Redis ([ARCHITECTURE.md](ARCHITECTURE.md)) |

## 12. Design decisions to confirm

These choices answer points left open by the BRD and PRD. They need Product Owner and client agreement:

| # | Decision taken | Why | Affects |
| --- | --- | --- | --- |
| D1 | `residents.mobile` is optional, for family members with no phone | Children and elderly parents can't otherwise be recorded; BRD Assumption 1 says everyone has a mobile | RULE-02, PRD §9 |
| D2 | One person in many flats = one `residents` row, many `flat_residents` rows. The importer groups rows by mobile, so the same mobile on different flats is **not** a duplicate error | PRD §9 currently flags this as an error, which breaks BR-04 | PRD §9 |
| D3 | RULE-04 is enforced as one active **tenant** per flat; co-tenants are recorded as family in the tenant household | Simplest reading of "one tenant household" | RULE-04 |
| D4 | A DPDP erasure request **anonymises** a resident (personal fields cleared, `anonymised_at` set) instead of deleting the row; audit values are redacted by a controlled job | Reconciles RULE-07 (keep history) with the DPDP Act | BRD §8, PRD §11, PRD §16 Q7 |
| D5 | `settings` defaults confirmed: family auto-approve **on**, billing party **owner**, tenant ID proof **optional**, SMS invite on import **off** | Locked defaults for PRD §16 Q1–Q6; changeable per apartment | PRD §16 |
| D6 | A **guard** role exists alongside security supervisor | RULE-09 and FR-46 mention guards; PRD §8 had no guard column | PRD §8 |
| D7 | Staff and super admins may log in to the portal with a password; residents use OTP only | PRD §11 mentions hashed passwords but no flow used them | PRD §11 |
| D8 | Society Admins can create and manage society staff logins within their own apartment (in addition to Super Admin) | Removes operational bottleneck while `memberships` and `roles` guardrails prevent privilege escalation | PRD §8 |
| D9 | **One schema (`app`) for every apartment**, with `society_id` on apartment tables and row-level security for isolation (chosen 22-11-2026, replacing the schema-per-apartment layout chosen 15-11-2026) | One set of migrations and one `INSERT` per new apartment, while the database still refuses cross-apartment access | This whole document |
| D10 | The super admin configures modules, roles, permissions and per-person overrides. The apartment's admin may also choose **which modules each role sees** (requested 15-11-2026), but can't change permissions inside a module until confirmed | Keeps one owner of access policy while letting each apartment arrange its staff | PRD §8 |
| D11 | Modules and permissions are switched on for the whole apartment; every module's tables exist for all apartments whether or not the module is on. Switching a module off hides it but keeps its data | Turning a module back on loses nothing | §4a |
| D12 | Suggested module lists: accountant (Resident & Flat, Billing, Reports, Communication); supervisor (Resident & Flat, Visitor & Gate, Vendor & Help, Parking, Communication); guard (Resident & Flat, Visitor & Gate, Vendor & Help, Parking); owner and tenant (all resident-facing modules); family (Resident & Flat, Visitor & Gate, Helpdesk, Amenities, Communication) | A starting point; each apartment can change its copy | `db/seed.sql` |
| D13 | An eighth default staff role, **Facility Manager**, works helpdesk complaints. It sees Resident & Flat, Helpdesk, Vendor & Help, Facility & Utility and Communication by default | No existing role fits the person who assigns and fixes complaints | `db/seed.sql`, docs/modules/maintenance-helpdesk.md |
| D14 | `audit_logs.action` checks the name format instead of a fixed list, so each module can add actions (`check_in`, `issue`, `assign` …) without changing migration 1 | A fixed list would need every module to rewrite it | migration 1 |
| D15 | All 12 modules now have finalized specifications: screens, user flows, API endpoints, notifications, acceptance criteria, and confirmed decisions | Removes draft placeholders across all module docs | docs/modules/ |
| D16 | For society-wide things (amenities, notices, vendors, tariffs, categories), a resident's `own_flat` scope means "what is offered to my flat", since residents can never have scope `all` | Keeps the BR-13 guardrail without a separate scope | §4a, `db/seed.sql` |
| D17 | The notification centre (`notifications`, `notification_preferences`) is created by the Communication migration but used by every module, whether or not Communication is switched on | One place to queue and read every message | migration 8 |
| D18 | The API sets `TimeZone = 'Asia/Kolkata'` (or the apartment's zone) for every request, because amenity opening hours and "today" figures depend on it | Timestamps are stored with time zone; local times need one fixed zone | migrations 6, 10 |
| D19 | Document numbers (bills, receipts, tickets, bookings) and codes (visitor passes, helper entry codes, vehicle stickers) are unique **per apartment**, not across the platform | Each apartment keeps its own INV/2026-27/00001 series, as it did with one schema each | migrations 2 – 7 |

## 13. Setting up a database

```bash
# once per environment (as the owner role, which needs CREATEROLE for migration 0)
createdb smartgate
psql -d smartgate -v ON_ERROR_STOP=1 -f db/setup.sql                     # every migration, then db/seed.sql
psql -d smartgate -c "ALTER ROLE smartgate_api LOGIN PASSWORD '…'"     # ops, never committed
```

There is no per-apartment step: the API creates an apartment by inserting its `societies` row (§4).

Each migration runs in one transaction, so it either applies completely or not at all.

At scale, apply monthly partitioning on high-growth tables (`audit_logs`, `visits`, `vehicle_movements`, `notifications`, `helper_attendance`, `ticket_events`), route read/report workloads to PostgreSQL Read Replicas, offload hot lookups (`otp_challenges`, RBAC permissions, active gate passes, live dashboard counters) to Redis, and batch sequence allocation—see [ARCHITECTURE.md](ARCHITECTURE.md) for the full single-database scaling blueprint.

---

## Document History

| Version | Date | Author | Change |
| --- | --- | --- | --- |
| 1.0 | 15-11-2026 | Product team | First draft: schema-per-apartment layout, platform and apartment tables, provisioning, roles, modules and configurable permissions |
| 1.1 | 22-11-2026 | Product team | Single-schema layout (D9): one `app` schema, `society_id` and row-level security on apartment tables, composite foreign keys, apartments created by one `INSERT`, one set of migrations in `db/migrations/`; `platform.society_daily_metrics` replaced by `v_platform_daily_metrics`; D19 added |
| 1.2 | 14-12-2026 | Architecture & Product team | Linked §11 and §13 to [ARCHITECTURE.md](ARCHITECTURE.md) for single-DB scaling to 10M+ users (Read Replicas, monthly partitioning, Redis caching, and lock/bottleneck elimination) |
| 1.3 | 14-12-2026 | Product & Architecture team | Finalized D5, D8, and D15; added migration 12 (`0012_accounting_ledger_and_saas.sql`) for double-entry bookkeeping and SaaS billing |
