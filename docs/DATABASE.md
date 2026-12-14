# SMART GATE — Database Design for All 12 Modules

**Product:** SMART GATE — Multi-Society Residential ERP Platform
**Document ID:** SG-DB
**Version:** 1.0 (Draft)
**Date:** 22 November 2026
**Status:** For review
**Related documents:** [README.md](README.md) · [DB.md](DB.md) (design rules and decisions) · [PRD.md](PRD.md) · [ARCHITECTURE.md](ARCHITECTURE.md) (single-DB scaling & analytics) · [modules/](modules/)

> This is the catalogue of the whole SMART GATE database: every module, every table, how they link and where they are defined. The reasons behind the design (isolation, roles, guardrails, decisions D1 – D19) are in [DB.md](DB.md); screens and user flows are in each module's document. The runnable SQL is in [db/migrations/](../db/migrations/). If this document and the SQL disagree, the SQL wins; fix this document in the same pull request.

In this document **apartment** and **society** mean the same thing: one residential complex on the platform.

---

## Contents

- [1. The 12 modules at a glance](#1-the-12-modules-at-a-glance)
- [2. Layout and conventions](#2-layout-and-conventions)
- [3. How the modules depend on each other](#3-how-the-modules-depend-on-each-other)
- [4. Module 1 — Platform & Super Admin](#4-module-1--platform--super-admin)
- [5. Module 2 — Access Control](#5-module-2--access-control)
- [6. Module 3 — Resident & Flat Management](#6-module-3--resident--flat-management)
- [7. Module 4 — Visitor & Gate Management](#7-module-4--visitor--gate-management)
- [8. Module 5 — Accounting & Finance](#8-module-5--accounting--finance)
- [9. Module 6 — Maintenance & Helpdesk](#9-module-6--maintenance--helpdesk)
- [10. Module 7 — Vendor & Domestic Help](#10-module-7--vendor--domestic-help)
- [11. Module 8 — Amenities & Facility Booking](#11-module-8--amenities--facility-booking)
- [12. Module 9 — Vehicle & Parking](#12-module-9--vehicle--parking)
- [13. Module 10 — Communication](#13-module-10--communication)
- [14. Module 11 — Facility & Utility](#14-module-11--facility--utility)
- [15. Module 12 — Reports & Analytics](#15-module-12--reports--analytics)
- [16. Links between modules](#16-links-between-modules)
- [17. Shared functions and automatic behaviour](#17-shared-functions-and-automatic-behaviour)
- [18. Growth and maintenance](#18-growth-and-maintenance)

---

## 1. The 12 modules at a glance

Modules 1 and 2 are the **platform layer**: always on, used by every apartment, and not listed in the `modules` table (that table lists only the ten modules a super admin can switch on or off per apartment). Modules 3 – 12 are the **business modules**.

| # | Module | Code | Kind | Migration | Tables | Views | Permissions | Design |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | Platform & Super Admin | — | Platform, always on | 0, 12 | 10 | — | — (super admins may do everything) | [DB.md §4](DB.md#4-what-the-super-admin-creates) |
| 2 | Access Control | — | Platform, always on | 0 | 10 | 5 | — (configured by the super admin) | [DB.md §4a](DB.md#4a-modules-and-access-control) |
| 3 | Resident & Flat Management | `resident_flat` | Business, core (can't be switched off) | 1 | 12 | 3 | 22 | [resident-flat.md](modules/resident-flat.md) |
| 4 | Visitor & Gate Management | `visitor_gate` | Business | 2 | 4 | 1 | 15 | [visitor-gate.md](modules/visitor-gate.md) |
| 5 | Accounting & Finance | `accounting_finance` | Business | 3, 12 | 15 | 5 | 25 | [accounting-finance.md](modules/accounting-finance.md) |
| 6 | Maintenance & Helpdesk | `maintenance_helpdesk` | Business | 4 | 6 | 1 | 13 | [maintenance-helpdesk.md](modules/maintenance-helpdesk.md) |
| 7 | Vendor & Domestic Help | `vendor_help` | Business | 5 | 6 | 1 | 16 | [vendor-help.md](modules/vendor-help.md) |
| 8 | Amenities & Facility Booking | `amenities_booking` | Business | 6 | 3 | — | 10 | [amenities-booking.md](modules/amenities-booking.md) |
| 9 | Vehicle & Parking | `vehicle_parking` | Business | 7 | 5 | 1 | 16 | [vehicle-parking.md](modules/vehicle-parking.md) |
| 10 | Communication | `communication` | Business | 8 | 9 | 1 | 12 | [communication.md](modules/communication.md) |
| 11 | Facility & Utility | `facility_utility` | Business | 9 | 6 | 2 | 16 | [facility-utility.md](modules/facility-utility.md) |
| 12 | Reports & Analytics | `reports_analytics` | Business | 10, 11 | 6 | 3 (+1 MV) | 6 | [reports-analytics.md](modules/reports-analytics.md) |
| | **Total** | | | **13 files** | **92** | **23 (+1 MV)** | **151** | |

20 tables belong to the platform layer and 72 are apartment tables. Every business module needs Resident & Flat; the super admin can switch the other nine on or off per apartment.

## 2. Layout and conventions

The full rules are in [DB.md §1 – §3](DB.md#1-layout-one-schema-for-every-apartment). In short:

- **One PostgreSQL database, one schema (`app`)** for every apartment. PostgreSQL 15 or later.
- **Platform tables** (modules 1 and 2) are shared by the whole platform. The API filters them by apartment itself.
- **Apartment tables** (modules 3 – 12) carry `society_id` on every row. **Row-level security** shows each request only the apartment it selected with `set_config('app.society_id', …, true)`; with no apartment selected, any query on them fails.
- **Links inside an apartment** are composite foreign keys `(society_id, x_id)`, so a row can't point at another apartment's data. Unique rules start with `society_id` (they are per apartment).
- **Standard columns:** `id` (uuid; bigint for high-volume logs), `society_id`, `created_at`, `updated_at` (kept by trigger), `created_by`, `updated_by` (→ `users`). The tables below list only the columns that matter beyond these.
- **Status and type columns** are `text` + `CHECK`. **Money** is `numeric(12,2)` in rupees. **Timestamps** are `timestamptz`.
- **Nothing with history is deleted** (RULE-07). The API role has no `DELETE` on apartment tables; rows are deactivated, cancelled, ended or moved out.
- **Views** run with the caller's rights, so they show the current apartment only. The one exception is `v_platform_daily_metrics` (module 12).

In the ER diagrams, `||--o{` means "one to many", `|o--o{` means "optional one to many", and `||--||` means "exactly one". Standard columns and `society_id` are left out of the diagrams.

## 3. How the modules depend on each other

An arrow means "has foreign keys into". Migrations run in number order, so a module only references modules with a lower migration number.

```mermaid
flowchart TB
    P["1 · Platform & Super Admin<br/>users · societies · plans"]
    AC["2 · Access Control<br/>modules · roles · permissions · memberships"]
    RF["3 · Resident & Flat<br/>blocks · floors · flats · residents"]
    VG["4 · Visitor & Gate"]
    AF["5 · Accounting & Finance"]
    MH["6 · Maintenance & Helpdesk"]
    VH["7 · Vendor & Domestic Help"]
    AB["8 · Amenities & Booking"]
    VP["9 · Vehicle & Parking"]
    CM["10 · Communication"]
    FU["11 · Facility & Utility"]
    RA["12 · Reports & Analytics"]

    AC --> P
    RF --> P
    RF -. "resident membership kept in step" .-> AC
    VG --> RF
    AF --> RF
    MH --> RF
    MH -- "ticket numbers" --> AF
    VH --> RF
    VH -- "gates" --> VG
    AB --> RF
    AB -- "booking fee bill" --> AF
    VP --> RF
    VP -- "gates, visits" --> VG
    VP -- "fine bill" --> AF
    CM --> RF
    FU --> RF
    FU -- "AMC vendors" --> VH
    FU -- "breakdown tickets" --> MH
    FU -- "expenses, usage bills" --> AF
    RA -- "reads every module" --> RF
```

Every apartment table also references `societies` (module 1) through `society_id`, and most reference `users` through `created_by` / `updated_by`; those arrows are left out.

---

## 4. Module 1 — Platform & Super Admin

**Migration:** [0000_platform.sql](../db/migrations/0000_platform.sql) · **Isolation:** platform tables (no row-level security)

Logins and profiles for everyone on the platform, apartment profiles and plans, the platform audit log, and migration bookkeeping. Inserting a `societies` row creates an apartment: triggers from each migration add its default rows ([DB.md §4](DB.md#4-what-the-super-admin-creates)).

```mermaid
erDiagram
    plans ||--o{ societies : "plan_id"
    users ||--o{ otp_challenges : "user_id"
    users ||--o{ user_devices : "user_id"
    societies |o--o{ platform_audit_logs : "society_id"
    users |o--o{ platform_audit_logs : "actor_user_id"
```

| Table | Purpose | Key columns | Rules the database enforces |
| --- | --- | --- | --- |
| `users` | One login and profile per person: super admins, staff and residents | `full_name`, `mobile`, `email`, `photo_url`, `password_hash`, `is_super_admin`, `status`, `last_login_at` | Mobile is 10 digits and unique; email unique when present; status active / disabled |
| `otp_challenges` | OTP codes for login and mobile change (PRD §11) | `mobile`, `purpose`, `user_id`, `code_hash`, `attempts`, `expires_at`, `consumed_at` | Only the hash is stored; at most 3 attempts; expiry after creation |
| `user_devices` | Push notification tokens | `user_id`, `platform` (android / ios / web), `fcm_token`, `last_seen_at` | Token unique |
| `plans` | Subscription plans | `code`, `name`, `max_flats`, `monthly_price`, `annual_price`, `per_flat_price`, `trial_days`, `included_modules`, `is_active` | Code unique |
| `society_subscriptions` | Active SaaS subscriptions per apartment | `society_id`, `plan_id`, `billing_cycle`, `status`, `trial_ends_at`, `current_period_start`, `current_period_end` | One live subscription per apartment |
| `platform_invoices` | Platform GST invoices to apartments | `invoice_number`, `society_id`, `subscription_id`, `subtotal`, `tax_amount`, `total_amount`, `status` | Total = subtotal + tax |
| `platform_payments` | SaaS invoice payments | `platform_invoice_id`, `amount`, `gateway`, `gateway_order_id`, `gateway_payment_id`, `status` | Unique gateway IDs |
| `societies` | Apartment profile; inserting a row creates the apartment | `code` (e.g. `green-park`), `name`, `registration_number`, address, `pincode`, contact name / mobile / email, `logo_url`, `plan_id`, `plan_valid_until`, `status` | Code format and uniqueness; status active / suspended / closed |
| `platform_audit_logs` | Platform changes: apartments, logins, roles, super admins, modules, permissions | `society_id`, `entity`, `entity_id`, `action`, `actor_user_id`, `old_value`, `new_value`, `ip_address`, `user_agent` | Append-only (updates and deletes refused); fixed list of actions |
| `schema_migrations` | Which migrations have run | `version`, `name`, `applied_at` | A migration can't run twice; owner only |

**Functions:** `current_society_id()`, `enable_society_isolation()`, `check_society_isolation()`, `society_init_trigger()`, `init_society_platform()` (switches on core modules for a new apartment). See §17.

## 5. Module 2 — Access Control

**Migration:** [0000_platform.sql](../db/migrations/0000_platform.sql) · **Isolation:** platform tables · **Seed data:** [db/seed.sql](../db/seed.sql)

Which modules each apartment has, which roles see which modules, what each role may do, and which apartments each login may enter. Three layers, each narrowing the one above: apartment modules → modules per role → permissions ([DB.md §4a](DB.md#4a-modules-and-access-control)).

```mermaid
erDiagram
    modules ||--o{ module_dependencies : "module_code / requires_code"
    societies ||--o{ society_modules : "society_id"
    modules ||--o{ society_modules : "module_code"
    modules ||--o{ permissions : "module_code"
    societies |o--o{ roles : "society_id (NULL = default role)"
    roles ||--o{ role_permissions : "role_id"
    permissions ||--o{ role_permissions : "permission_code"
    societies ||--o{ society_role_modules : "society_id"
    modules ||--o{ society_role_modules : "module_code"
    modules ||--o{ role_module_defaults : "module_code"
    users ||--o{ memberships : "user_id"
    societies ||--o{ memberships : "society_id"
    roles |o--o{ memberships : "role_id (staff)"
    memberships ||--o{ membership_permission_overrides : "membership_id"
    permissions ||--o{ membership_permission_overrides : "permission_code"
```

| Table | Purpose | Key columns | Rules the database enforces |
| --- | --- | --- | --- |
| `modules` | The ten switchable business modules | `code`, `name`, `is_core`, `config_schema`, `default_config`, `sort_order` | Code format |
| `module_dependencies` | Which modules need which | (`module_code`, `requires_code`) | A module can't need itself |
| `society_modules` | Layer 1: modules switched on per apartment, and their settings | (`society_id`, `module_code`), `is_enabled`, `config`, `enabled_at`, `disabled_at` | Core module can't be switched off; needed modules must be on first and stay on while used |
| `permissions` | Every action that can be allowed (`module.resource.action`) | `code`, `module_code`, `resource`, `action`, `allowed_base_codes`, `guardrail_reason` | Code matches its parts; a guardrail always has a reason |
| `roles` | Default roles (no apartment) and per-apartment roles | `society_id`, `code`, `name`, `kind` (staff / resident), `base_code`, `is_system`, `is_active` | Code unique per apartment; custom staff roles can't reuse a default code; resident roles keep owner / tenant / family codes |
| `role_permissions` | Layer 3: what each role may do | (`role_id`, `permission_code`), `scope` (all / own_flat / self) | Guardrails: guards never get full mobiles (RULE-09), only admins approve (RULE-05), residents never get scope `all` (BR-13) |
| `society_role_modules` | Layer 2: which switched-on modules each role sees per apartment | (`society_id`, `role_code`, `module_code`) | Only switched-on modules; never for society-admin roles (they see all) |
| `role_module_defaults` | Suggested module list per default role, copied when a module is first switched on | (`role_code`, `module_code`) | Only the seven non-admin default roles |
| `memberships` | Which apartments a login may enter, and as what | `user_id`, `society_id`, `kind` (staff / resident), `role_id`, `is_active` | Staff need an active staff role of the same apartment (or a default role); one resident membership per login per apartment |
| `membership_permission_overrides` | Per-person additions and removals | `membership_id`, `permission_code`, `effect` (allow / deny), `scope`, `reason` | One per person per permission; residents can only lose permissions; additions obey the role guardrails |

**Views the API reads:** `v_society_roles` (roles that apply in each apartment), `v_role_modules` (modules each role sees), `v_staff_modules` (a staff login's menu), `v_staff_permissions` (role + added − removed, inside visible modules), `v_resident_role_permissions` (owner / tenant / family permissions per apartment).

**Default data:** 8 roles (society admin, accountant, security supervisor, guard, facility manager, owner, tenant, family), 145 permissions and 259 default grants plus everything for the society admin.

---

## 6. Module 3 — Resident & Flat Management

**Code:** `resident_flat` (core) · **Migration:** [0001_resident_flat.sql](../db/migrations/0001_resident_flat.sql) · **Design:** [resident-flat.md](modules/resident-flat.md), [DB.md §6](DB.md#6-apartment-tables)

The apartment's master register. Every other business module reads from it.

```mermaid
erDiagram
    societies ||--|| settings : "one per apartment"
    blocks ||--o{ floors : "block_id"
    blocks ||--o{ flats : "block_id"
    floors ||--o{ flats : "floor_id (same block)"
    flat_types |o--o{ flats : "flat_type_id"
    users |o--o{ residents : "user_id (one per apartment)"
    flats ||--o{ flat_residents : "flat_id"
    residents ||--o{ flat_residents : "resident_id"
    flats ||--o{ resident_requests : "flat_id"
    residents ||--o{ resident_requests : "resident_id / invited_by"
    flat_residents |o--o{ resident_requests : "set on approval"
    import_jobs ||--o{ import_job_rows : "import_job_id"
    import_jobs ||--o{ import_job_issues : "import_job_id"
    flats |o--o{ import_job_rows : "flat_id"
    residents |o--o{ import_job_rows : "resident_id"
```

| Table | Purpose | Key columns | Rules the database enforces |
| --- | --- | --- | --- |
| `settings` | The apartment's choices (one row, keyed by `society_id`) | `family_auto_approve`, `default_billing_party`, `tenant_id_proof_required`, `sms_invite_on_import`, `lease_reminder_days` | Created with the apartment; reminder 1 – 365 days |
| `flat_types` | Configurable types: 1BHK, Villa, Shop … (FR-05) | `name`, `is_active` | Name unique per apartment |
| `blocks` | Towers or wings | `name`, `code`, `floor_count`, `basement_count`, `is_active` | Name and code unique per apartment (RULE-01) |
| `floors` | Floors of a block | `block_id`, `level` (B2 = −2, G = 0 …), `label` | Level and label unique per block |
| `flats` | Units | `block_id`, `floor_id`, `flat_number`, `flat_type_id`, `area_sqft`, `occupancy_status`, `occupancy_overridden`, `billing_party`, `is_active` | Flat number unique per block (RULE-01); floor in the same block; occupancy kept by trigger (FR-06) |
| `residents` | A person in this apartment | `user_id`, `full_name`, `mobile`, `email`, `photo_url`, ID proof type / number / file, emergency contact, `status`, `anonymised_at` | Mobile unique per apartment when present (RULE-02); one row per login per apartment; anonymised rows have no personal fields |
| `flat_residents` | One person's stay in one flat | `flat_id`, `resident_id`, `role` (owner / tenant / family), `household`, `relationship`, `lives_here`, `is_primary`, `source`, `move_in_date`, `lease_end_date`, `move_out_date`, `status` | One primary contact (RULE-03) and one tenant (RULE-04) per flat; tenants need a move-in date (RULE-06); moved out needs a date |
| `resident_requests` | Approvals queue (FR-33 – FR-38) | `flat_id`, `resident_id`, `requested_role`, `household`, `source`, `invited_by_resident_id`, `move_in_date`, `status`, `decision_reason`, `info_request_note`, `reviewed_by`, `flat_resident_id` | One open request per person per flat; rejection needs a reason (FR-36); approval needs the created link |
| `import_jobs` | One Excel / CSV upload (FR-30) | `file_name`, `file_format`, `file_size_bytes`, `status`, row counts, `send_sms_invites`, `error_report_url`, `uploaded_by` | ≤ 5 MB, ≤ 5,000 rows |
| `import_job_rows` | Parsed rows kept between preview and confirm | `import_job_id`, `row_number`, `data`, `outcome`, `flat_id`, `resident_id` | Row number unique per job |
| `import_job_issues` | Preview and error report (FR-26, FR-29) | `import_job_id`, `row_number`, `column_name`, `severity`, `message` | Severity warning / error |
| `audit_logs` | Every change in the apartment, all modules (FR-47) | `entity`, `entity_id`, `action`, `actor_user_id`, `old_value`, `new_value`, `ip_address`, `user_agent` | Append-only; action name format checked so every module can add actions |

**Views:** `v_current_flat_residents` (active people per flat), `v_guard_directory` (name, flat, photo, masked mobile; RULE-09), `v_occupancy_summary` (per block, PRD §13).
**Automatic:** occupancy recalculated when stays change; resident memberships kept in step with `residents` (§17).

## 7. Module 4 — Visitor & Gate Management

**Code:** `visitor_gate` · **Migration:** [0002_visitor_gate.sql](../db/migrations/0002_visitor_gate.sql) · **Design:** [visitor-gate.md](modules/visitor-gate.md)

Pre-approved guest passes, walk-in visitors approved by the flat, entry and exit at the gate, and blocked visitors.

```mermaid
erDiagram
    flats ||--o{ visitor_passes : "flat_id"
    residents ||--o{ visitor_passes : "created_by_resident_id"
    gates ||--o{ visits : "gate_id"
    flats ||--o{ visits : "flat_id"
    visitor_passes |o--o{ visits : "pass_id"
    residents |o--o{ visits : "decided_by_resident_id"
    users ||--o{ visits : "entry / exit recorded by"
```

| Table | Purpose | Key columns | Rules the database enforces |
| --- | --- | --- | --- |
| `gates` | Gates of the apartment | `name`, `is_active` | Name unique per apartment; *Main gate* created with the apartment |
| `visitor_passes` | Guest passes created by residents | `flat_id`, `created_by_resident_id`, visitor name / mobile, `guest_count`, `purpose`, `code` (6 digits), `valid_from`, `valid_until`, `max_entries`, `entries_used`, `status` | Valid at most 30 days; one active pass per code per apartment; entries never exceed the maximum |
| `visits` | Every arrival at a gate | `gate_id`, `flat_id`, `pass_id`, visitor name / mobile / photo, `guest_count`, `purpose`, `company`, `vehicle_number`, `approval`, `decided_by_resident_id`, `status`, `entry_at`, `exit_at`, `entry_recorded_by`, `exit_recorded_by` | Pre-approved ⇔ has a pass; only approved visitors go inside; exit after entry; a pass is used up atomically by trigger |
| `blocked_visitors` | Visitors refused entry, by mobile | `visitor_mobile`, `visitor_name`, `reason`, `is_active` | One active block per mobile per apartment |

**Views:** `v_visitors_inside`.

## 8. Module 5 — Accounting & Finance

**Code:** `accounting_finance` · **Migrations:** [0003_accounting_finance.sql](../db/migrations/0003_accounting_finance.sql), [0012_accounting_ledger_and_saas.sql](../db/migrations/0012_accounting_ledger_and_saas.sql) · **Design:** [accounting-finance.md](modules/accounting-finance.md)

Maintenance billing per flat, online and offline payments, receipts, dues, society expenses, full double-entry bookkeeping (`ledger_accounts`, `journal_entries`, `journal_lines`), and bank statement reconciliation (`bank_statements`, `bank_statement_lines`). Also provides the shared document numbering used by Helpdesk and Amenities.

```mermaid
erDiagram
    societies ||--|| finance_settings : "one per apartment"
    charge_heads ||--o{ charge_head_rates : "charge_head_id"
    flat_types ||--o{ charge_head_rates : "flat_type_id"
    billing_cycles |o--o{ bills : "billing_cycle_id (regular bills)"
    flats ||--o{ bills : "flat_id"
    residents |o--o{ bills : "billed_to_resident_id"
    bills ||--o{ bill_lines : "bill_id"
    charge_heads |o--o{ bill_lines : "charge_head_id"
    flats ||--o{ payments : "flat_id"
    residents |o--o{ payments : "paid_by_resident_id"
    payments ||--o{ payment_allocations : "payment_id"
    bills ||--o{ payment_allocations : "bill_id"
```

| Table | Purpose | Key columns | Rules the database enforces |
| --- | --- | --- | --- |
| `finance_settings` | The module's settings (one row per apartment) | `bill_prefix`, `receipt_prefix`, `gstin`, `late_fee_type`, `late_fee_value`, `grace_days`, `online_payments` | Created with the apartment; percent late fee ≤ 100 |
| `number_sequences` | Gap-free numbers per apartment and financial year | (`society_id`, `kind`, `fiscal_year`), `last_number` | One counter per kind per year |
| `charge_heads` | What a flat is charged: Maintenance, Sinking fund … | `name`, `calculation` (fixed / per_sqft / per_flat_type), `amount`, `rate_per_sqft`, `tax_percent`, `is_active` | Name unique per apartment; the amount or rate its calculation needs |
| `charge_head_rates` | Amount per flat type for `per_flat_type` heads | (`charge_head_id`, `flat_type_id`), `amount` | One rate per head and type |
| `billing_cycles` | A billing period | `name`, `period_start`, `period_end`, `bill_date`, `due_date`, `status`, `issued_at`, `issued_by` | One cycle per period per apartment |
| `bills` | A bill to a flat | `bill_number`, `kind`, `billing_cycle_id`, `flat_id`, `billing_party`, `billed_to_resident_id`, dates, `subtotal`, `tax_amount`, `late_fee`, `total_amount`, `amount_paid`, `status` | Number unique per apartment; total = subtotal + tax + late fee; one live regular bill per flat per cycle; paid amount kept by trigger |
| `bill_lines` | Lines of a bill | `bill_id`, `charge_head_id`, `description`, `quantity`, `rate`, `amount`, `tax_percent`, `tax_amount` | Amounts ≥ 0 |
| `payments` | Online and offline payments | `receipt_number`, `flat_id`, `paid_by_resident_id`, `amount`, `channel`, `method`, `reference`, gateway ids, `status`, `paid_at`, `recorded_by` | Receipt and gateway ids unique per apartment; online needs a gateway order; cheques need a reference; succeeded needs a receipt |
| `payment_allocations` | How a payment is applied to bills | (`payment_id`, `bill_id`), `amount` | Same flat; only issued bills; never more than the payment or the bill |
| `expenses` | Money paid out by the society | `category`, `vendor_name`, `amount`, `expense_date`, `payment_method`, `attachment_url`, `status`, `approved_by` | No self-approval; rejection needs a reason |
| `ledger_accounts` | Society Chart of Accounts (13 system accounts seeded) | `code`, `name`, `account_type`, `parent_account_id`, `opening_balance`, `is_system` | Unique code and name per apartment |
| `journal_entries` | Double-entry accounting vouchers | `voucher_number`, `entry_date`, `source_type`, `source_id`, `narration`, `status`, `posted_at` | Must be balanced (`SUM(debit) = SUM(credit) > 0`) to post |
| `journal_lines` | Debit/credit legs of a journal entry | `journal_entry_id`, `account_id`, `debit`, `credit`, `line_memo` | Exactly one of debit or credit > 0; immutable once posted |
| `bank_statements` | Uploaded bank statements for reconciliation | `account_id`, `period_start`, `period_end`, `opening_balance`, `closing_balance`, `status` | Period end >= start |
| `bank_statement_lines` | Statement rows matched to payments/expenses | `statement_id`, `txn_date`, `utr_reference`, `amount`, `direction`, `match_status`, `matched_payment_id`, `matched_expense_id` | Matched line points to one payment or expense |

**Views:** `v_flat_dues`, `v_cycle_collection`, `v_trial_balance`, `v_income_expense`, `v_balance_sheet`.
**Functions:** `next_document_number()`, `allocate_document_numbers()` (batched block allocation), `init_society_ledger()`.

## 9. Module 6 — Maintenance & Helpdesk

**Code:** `maintenance_helpdesk` · **Migration:** [0004_maintenance_helpdesk.sql](../db/migrations/0004_maintenance_helpdesk.sql) · **Design:** [maintenance-helpdesk.md](modules/maintenance-helpdesk.md)

Complaints for a flat or a common area, assigned, worked and resolved by staff, with SLA targets, a timeline, comments and attachments.

```mermaid
erDiagram
    societies ||--|| helpdesk_settings : "one per apartment"
    ticket_categories ||--o{ tickets : "category_id"
    flats |o--o{ tickets : "flat_id (flat complaints)"
    residents |o--o{ tickets : "raised_by_resident_id"
    users ||--o{ tickets : "raised by / assigned to"
    tickets ||--o{ ticket_events : "ticket_id"
    tickets ||--o{ ticket_comments : "ticket_id"
    tickets ||--o{ ticket_attachments : "ticket_id"
    ticket_comments |o--o{ ticket_attachments : "comment_id"
```

| Table | Purpose | Key columns | Rules the database enforces |
| --- | --- | --- | --- |
| `helpdesk_settings` | The module's settings (one row per apartment) | `ticket_prefix`, `auto_close_days`, `reopen_window_days` | Created with the apartment |
| `ticket_categories` | Categories with a target resolution time | `name`, `sla_hours`, `default_assignee_user_id`, `is_active` | Name unique per apartment; 7 starting categories created with the apartment |
| `tickets` | Complaints | `ticket_number`, `category_id`, `location`, `flat_id`, `location_detail`, `raised_by_user_id`, `raised_by_resident_id`, `title`, `description`, `priority`, `status`, `assigned_to_user_id`, `due_at`, `resolved_at`, `closed_at`, `rating`, `feedback` | Number unique per apartment; flat complaints need a flat; assigned states need an assignee; rating only once resolved; number, SLA due time and timestamps set by trigger |
| `ticket_events` | Timeline: every status change and reassignment | `ticket_id`, `from_status`, `to_status`, `assigned_to`, `actor_user_id` | Written by trigger |
| `ticket_comments` | Conversation | `ticket_id`, `author_user_id`, `body`, `is_internal` | Internal notes are staff-only |
| `ticket_attachments` | Photos, PDFs, videos | `ticket_id`, `comment_id`, `file_url`, `content_type`, `size_bytes` | Allowed types only; ≤ 10 MB |

**Views:** `v_ticket_queue` (open tickets with overdue flag).

## 10. Module 7 — Vendor & Domestic Help

**Code:** `vendor_help` · **Migration:** [0005_vendor_help.sql](../db/migrations/0005_vendor_help.sql) · **Design:** [vendor-help.md](modules/vendor-help.md)

Daily help who work for one or more flats and enter through the gate, and the society's service vendors and contracts.

```mermaid
erDiagram
    helpers ||--o{ helper_flats : "helper_id"
    flats ||--o{ helper_flats : "flat_id"
    residents |o--o{ helper_flats : "added_by_resident_id"
    helpers ||--o{ helper_attendance : "helper_id"
    gates |o--o{ helper_attendance : "gate_id"
    helpers ||--o{ helper_reviews : "helper_id"
    residents ||--o{ helper_reviews : "resident_id"
    vendors ||--o{ vendor_contracts : "vendor_id"
```

| Table | Purpose | Key columns | Rules the database enforces |
| --- | --- | --- | --- |
| `helpers` | Maids, cooks, drivers, nannies … | `full_name`, `mobile`, `photo_url`, `helper_type`, ID proof, `police_verified`, `verified_on`, `verified_by`, `entry_code`, `status`, `blocked_reason` | Entry code unique among active helpers per apartment; verified needs date and verifier; blocked needs a reason |
| `helper_flats` | Which flats a helper works for, and when | `helper_id`, `flat_id`, `added_by_resident_id`, `work_days`, `start_time`, `end_time`, `start_date`, `end_date`, `status` | One active link per helper per flat; ended needs an end date |
| `helper_attendance` | Entry and exit at the gate | `helper_id`, `gate_id`, `entry_at`, `exit_at`, `entry_recorded_by`, `exit_recorded_by` | Inside only once at a time; only active helpers may enter |
| `helper_reviews` | Residents' ratings | `helper_id`, `resident_id`, `rating`, `comment` | One per resident per helper; rating 1 – 5 |
| `vendors` | Service companies: security agency, lift AMC … | `name`, `service_type`, `contact_name`, `mobile`, `email`, `gstin`, `address`, `is_active` | Name unique per service type per apartment |
| `vendor_contracts` | Contracts with vendors | `vendor_id`, `title`, `start_date`, `end_date`, `amount`, `billing_frequency`, `document_url`, `renewal_reminder_days`, `status` | End after start |

**Views:** `v_helpers_inside`.

## 11. Module 8 — Amenities & Facility Booking

**Code:** `amenities_booking` · **Migration:** [0006_amenities_booking.sql](../db/migrations/0006_amenities_booking.sql) · **Design:** [amenities-booking.md](modules/amenities-booking.md)

Clubhouse, gym, pool, party hall and courts, booked by residents in slots or whole days, optionally with a fee billed through Accounting.

```mermaid
erDiagram
    amenities ||--o{ amenity_closures : "amenity_id"
    amenities ||--o{ amenity_bookings : "amenity_id"
    flats ||--o{ amenity_bookings : "flat_id"
    residents ||--o{ amenity_bookings : "booked_by_resident_id"
    bills |o--o{ amenity_bookings : "bill_id (fee)"
```

| Table | Purpose | Key columns | Rules the database enforces |
| --- | --- | --- | --- |
| `amenities` | Bookable facilities | `name`, `location`, `capacity`, `booking_unit` (slot / day), `slot_minutes`, `open_time`, `close_time`, `advance_days`, `max_bookings_per_month`, `fee`, `deposit`, `requires_approval`, `rules`, `is_active` | Name unique per apartment; slot amenities need a slot length; closes after it opens |
| `amenity_closures` | Closed for maintenance or an event | `amenity_id`, `starts_at`, `ends_at`, `reason` | Ends after it starts |
| `amenity_bookings` | Bookings | `booking_number`, `amenity_id`, `flat_id`, `booked_by_resident_id`, `starts_at`, `ends_at`, `guest_count`, `status`, `fee`, `deposit`, `bill_id`, decision and cancellation fields | Number unique per apartment; trigger checks opening hours, closures, advance window, capacity and the monthly limit per flat, locking the amenity so two people can't take the last place |

## 12. Module 9 — Vehicle & Parking

**Code:** `vehicle_parking` · **Migration:** [0007_vehicle_parking.sql](../db/migrations/0007_vehicle_parking.sql) · **Design:** [vehicle-parking.md](modules/vehicle-parking.md)

Residents' vehicles and stickers, parking slots and allotments, vehicle movements at the gate, and parking violations.

```mermaid
erDiagram
    blocks |o--o{ parking_slots : "block_id"
    flats ||--o{ vehicles : "flat_id"
    residents |o--o{ vehicles : "owner_resident_id"
    parking_slots ||--o{ slot_allotments : "slot_id"
    flats ||--o{ slot_allotments : "flat_id"
    vehicles |o--o{ slot_allotments : "vehicle_id"
    vehicles |o--o{ vehicle_movements : "vehicle_id"
    visits |o--o{ vehicle_movements : "visit_id"
    gates |o--o{ vehicle_movements : "gate_id"
    vehicles |o--o{ parking_violations : "vehicle_id"
    parking_slots |o--o{ parking_violations : "slot_id"
    bills |o--o{ parking_violations : "fine_bill_id"
```

| Table | Purpose | Key columns | Rules the database enforces |
| --- | --- | --- | --- |
| `parking_slots` | Slots | `code`, `block_id`, `level_label`, `slot_type`, `is_covered`, `status`, `is_active` | Code unique per apartment; status kept in step with allotments |
| `vehicles` | Residents' vehicles | `flat_id`, `owner_resident_id`, `registration_number`, `vehicle_type`, `make`, `model`, `colour`, `sticker_number`, `rc_document_url`, `status` | Registration stored normalised (`KA01AB1234`); registration and sticker unique among active vehicles per apartment |
| `slot_allotments` | A slot allotted to a flat (and optionally a vehicle) | `slot_id`, `flat_id`, `vehicle_id`, `start_date`, `end_date`, `monthly_fee`, `status` | One active allotment per slot; blocked, inactive and visitor slots refused |
| `vehicle_movements` | Vehicles in and out at the gate | `registration_number`, `vehicle_id`, `visit_id`, `gate_id`, `direction`, `recorded_at`, `recorded_by` | Resident vehicle or visitor, not both; resident vehicle matched automatically |
| `parking_violations` | Wrong slot, no sticker, blocking … | `registration_number`, `vehicle_id`, `slot_id`, `violation_type`, `photo_url`, `reported_by`, `status`, `resolved_by`, `resolution_note`, `fine_bill_id` | Resolved or dismissed needs who and when; vehicle matched automatically |

**Views:** `v_vehicle_lookup` (guard lookup by registration; no mobile numbers).

## 13. Module 10 — Communication

**Code:** `communication` · **Migration:** [0008_communication.sql](../db/migrations/0008_communication.sql) · **Design:** [communication.md](modules/communication.md)

Notices to everyone or chosen blocks, flats or roles; polls; society documents; and the notification centre every module writes to (DB.md D17).

```mermaid
erDiagram
    notices ||--o{ notice_audiences : "notice_id"
    blocks |o--o{ notice_audiences : "block_id"
    flats |o--o{ notice_audiences : "flat_id"
    notices ||--o{ notice_reads : "notice_id"
    users ||--o{ notice_reads : "user_id"
    polls ||--o{ poll_options : "poll_id"
    polls ||--o{ poll_votes : "poll_id"
    poll_options ||--o{ poll_votes : "option_id (same poll)"
    flats ||--o{ poll_votes : "flat_id"
    residents ||--o{ poll_votes : "resident_id"
    users ||--o{ notifications : "user_id"
    users ||--o{ notification_preferences : "user_id"
```

| Table | Purpose | Key columns | Rules the database enforces |
| --- | --- | --- | --- |
| `notices` | Notices | `title`, `body`, `category`, `audience`, `attachment_url`, `is_pinned`, `requires_ack`, `send_push`, `send_sms`, `status`, `publish_at`, `published_at`, `expires_at` | Scheduled needs a time; published needs a time; expiry after publishing |
| `notice_audiences` | Who a "selected" notice goes to | `notice_id`, `block_id`, `flat_id`, `role_code` | Exactly one of block, flat or role per row |
| `notice_reads` | Who read or acknowledged | (`notice_id`, `user_id`), `read_at`, `acknowledged_at` | One row per person per notice |
| `polls` | Polls | `title`, `vote_per` (flat / resident), `voters`, `is_anonymous`, `allow_multiple`, `results_visible`, `starts_at`, `ends_at`, `status` | Ends after it starts |
| `poll_options` | Choices | `poll_id`, `label`, `sort_order` | Order unique per poll |
| `poll_votes` | Votes | `poll_id`, `option_id`, `flat_id`, `resident_id`, `voter_key`, `single_choice` | Option belongs to the poll; only while open; only eligible voters; one vote per flat or resident on single-choice polls |
| `society_documents` | Bye-laws, minutes, circulars … | `title`, `category`, `file_url`, `visibility`, `is_active` | — |
| `notifications` | Push / SMS / email / in-app messages from every module | `user_id`, `channel`, `module_code`, `template`, `title`, `body`, `data`, `entity`, `entity_id`, `priority`, `status`, `attempts`, `sent_at`, `read_at` | Failed needs an error; read needs a time; at most 10 attempts |
| `notification_preferences` | Which messages a person wants, per channel, in this apartment | (`society_id`, `user_id`, `template`, `channel`), `is_enabled` | One choice per template and channel |

**Views:** `v_poll_results`.

## 14. Module 11 — Facility & Utility

**Code:** `facility_utility` · **Migration:** [0009_facility_utility.sql](../db/migrations/0009_facility_utility.sql) · **Design:** [facility-utility.md](modules/facility-utility.md)

Society assets with preventive maintenance, and water, electricity and gas meters with readings and tariffs for usage billing.

```mermaid
erDiagram
    blocks |o--o{ assets : "block_id"
    vendors |o--o{ assets : "amc_vendor_id"
    assets ||--o{ maintenance_schedules : "asset_id"
    vendors |o--o{ maintenance_schedules : "vendor_id"
    assets ||--o{ maintenance_logs : "asset_id"
    maintenance_schedules |o--o{ maintenance_logs : "schedule_id"
    tickets |o--o{ maintenance_logs : "ticket_id (breakdown)"
    vendors |o--o{ maintenance_logs : "vendor_id"
    expenses |o--o{ maintenance_logs : "expense_id"
    flats |o--o{ meters : "flat_id (flat meters)"
    meters ||--o{ meter_readings : "meter_id"
    bills |o--o{ meter_readings : "bill_id"
```

| Table | Purpose | Key columns | Rules the database enforces |
| --- | --- | --- | --- |
| `assets` | Lifts, generators, pumps, CCTV … | `asset_code`, `name`, `category`, `block_id`, `location`, `make`, `model`, `serial_number`, `installed_on`, `warranty_until`, `amc_vendor_id`, `amc_until`, `status` | Code unique per apartment; warranty after installation |
| `maintenance_schedules` | Preventive maintenance plans | `asset_id`, `title`, `frequency`, `next_due_on`, `assigned_to_user_id`, `vendor_id`, `checklist`, `is_active` | Checklist is a JSON array |
| `maintenance_logs` | Work done | `asset_id`, `schedule_id`, `ticket_id`, `work_type`, `performed_on`, `performed_by_user_id`, `vendor_id`, `checklist_result`, `notes`, `cost`, `expense_id`, `attachment_url` | Done by staff or a vendor; preventive work needs a schedule; logging it moves the next due date forward |
| `meters` | Water / electricity / gas / DG meters | `meter_number`, `utility`, `scope` (flat / common), `flat_id`, `location`, `multiplier`, `unit`, `is_active` | Number unique per utility per apartment; flat meters need a flat |
| `meter_readings` | Readings | `meter_id`, `reading_date`, `reading`, `consumption`, `is_meter_reset`, `is_estimated`, `photo_url`, `bill_id`, `recorded_by` | One reading per meter per day; a lower reading is refused unless it's a reset; consumption set by trigger |
| `utility_tariffs` | Slab tariffs for usage billing | `utility`, `slab_from`, `slab_to`, `rate`, `fixed_charge`, `effective_from`, `effective_to` | One slab start per utility and date per apartment |

**Views:** `v_maintenance_due`, `v_monthly_consumption`.

## 15. Module 12 — Reports & Analytics

**Code:** `reports_analytics` · **Migrations:** [0010_reports_analytics.sql](../db/migrations/0010_reports_analytics.sql), [0011_scale_and_analytics.sql](../db/migrations/0011_scale_and_analytics.sql) · **Design:** [reports-analytics.md](modules/reports-analytics.md), [ARCHITECTURE.md](ARCHITECTURE.md)

Today's dashboard across all modules (`society_live_counters` + `v_dashboard_live`), intraday hourly and daily snapshots for trend charts, transactional outbox (`outbox_events`), scheduled report files, and the super admin's view across apartments.

```mermaid
erDiagram
    societies ||--|| society_live_counters : "one per apartment"
    societies ||--o{ hourly_metrics : "society_id"
    societies ||--o{ daily_metrics : "society_id"
    societies ||--o{ outbox_events : "society_id"
    report_schedules |o--o{ report_runs : "schedule_id"
    users |o--o{ report_runs : "requested_by"
```

| Table | Purpose | Key columns | Rules the database enforces |
| --- | --- | --- | --- |
| `daily_metrics` | One number per metric per day (optionally per block, category …) | (`society_id`, `metric_date`, `metric_code`, `dimension`), `value`, `computed_at` | Metric code format `area.name`; one value per day, metric and dimension |
| `hourly_metrics` | Intraday hourly trend numbers (partitioned monthly) | (`society_id`, `metric_hour`, `metric_code`, `dimension`), `value`, `computed_at` | Metric code format `area.name`; one value per hour, metric and dimension |
| `society_live_counters` | Pre-aggregated live headline numbers (1 row per apartment) | `counters_date`, 16 headline KPI counts/amounts, `updated_at` | Non-negative checks; initialized per apartment |
| `outbox_events` | Transactional outbox (partitioned monthly) | `event_type`, `aggregate_type`, `aggregate_id`, `payload`, `idempotency_key`, `status`, `attempts` | Valid event type format; deduplication index when `idempotency_key` set |
| `report_schedules` | Reports people receive regularly | `report_code`, `title`, `parameters`, `format`, `frequency`, `recipient_user_ids`, `next_run_at`, `is_active` | 1 – 50 recipients |
| `report_runs` | Every generated file | `schedule_id`, `report_code`, `parameters`, `format`, `status`, `file_url`, `row_count`, `error`, `requested_by`, `started_at`, `finished_at` | Succeeded needs a file; failed needs an error |

**Views:** `v_dashboard_live` (O(1) read of `society_live_counters`), `v_dashboard_today` (one row of headline numbers computed live), `v_platform_daily_metrics` (every apartment's numbers for the super admin; read-only), plus `mv_platform_daily_metrics` (concurrent-refreshable materialized view for Read Replicas).
**Functions:** `snapshot_daily_metrics(date)`, `snapshot_hourly_metrics(timestamptz)`, `refresh_society_live_counters(date)`, `apply_live_counter_deltas(...)`; all refuse to run as the owner role.

---

## 16. Links between modules

The foreign keys that cross a module boundary (besides `society_id` and the `users` columns, which every module has):

| From (module) | Column | To (module) |
| --- | --- | --- |
| `roles`, `memberships`, `society_modules`, `society_role_modules` (Access Control) | `society_id` | `societies` (Platform) |
| `residents` (Resident & Flat) | `user_id` | `users` (Platform); keeps `memberships` (Access Control) in step |
| `visitor_passes`, `visits` (Visitor & Gate) | `flat_id`, resident ids | `flats`, `residents` (Resident & Flat) |
| `charge_head_rates` (Accounting) | `flat_type_id` | `flat_types` (Resident & Flat) |
| `bills`, `payments` (Accounting) | `flat_id`, resident ids | `flats`, `residents` (Resident & Flat) |
| `tickets` (Helpdesk) | `flat_id`, `raised_by_resident_id` | `flats`, `residents` (Resident & Flat) |
| `tickets` (Helpdesk) | ticket number | `next_document_number` (Accounting) |
| `helper_flats`, `helper_reviews` (Vendor & Help) | `flat_id`, resident ids | `flats`, `residents` (Resident & Flat) |
| `helper_attendance` (Vendor & Help) | `gate_id` | `gates` (Visitor & Gate) |
| `amenity_bookings` (Amenities) | `flat_id`, `booked_by_resident_id` | `flats`, `residents` (Resident & Flat) |
| `amenity_bookings` (Amenities) | `bill_id`; booking number | `bills`, `next_document_number` (Accounting) |
| `parking_slots` (Parking) | `block_id` | `blocks` (Resident & Flat) |
| `vehicles`, `slot_allotments` (Parking) | `flat_id`, `owner_resident_id` | `flats`, `residents` (Resident & Flat) |
| `vehicle_movements` (Parking) | `visit_id`, `gate_id` | `visits`, `gates` (Visitor & Gate) |
| `parking_violations` (Parking) | `fine_bill_id` | `bills` (Accounting) |
| `notice_audiences`, `poll_votes` (Communication) | `block_id`, `flat_id`, `resident_id` | `blocks`, `flats`, `residents` (Resident & Flat) |
| `assets` (Facility & Utility) | `block_id`; `amc_vendor_id` | `blocks` (Resident & Flat); `vendors` (Vendor & Help) |
| `maintenance_schedules`, `maintenance_logs` (Facility & Utility) | `vendor_id` | `vendors` (Vendor & Help) |
| `maintenance_logs` (Facility & Utility) | `ticket_id`; `expense_id` | `tickets` (Helpdesk); `expenses` (Accounting) |
| `meters` (Facility & Utility) | `flat_id` | `flats` (Resident & Flat) |
| `meter_readings` (Facility & Utility) | `bill_id` | `bills` (Accounting) |
| `v_dashboard_today` (Reports) | reads | Resident & Flat, Visitor & Gate, Vendor & Help, Accounting, Helpdesk, Amenities, Parking, Facility & Utility |
| `notifications` (Communication) | written by | every module (D17) |
| `audit_logs` (Resident & Flat) | written by | every module (FR-47) |

Because modules can be switched off per apartment (D11), a module's tables exist for every apartment; a switched-off module simply has no rows, and a link to it (for example a booking without a bill) stays empty.

## 17. Shared functions and automatic behaviour

| What | Where | Does |
| --- | --- | --- |
| `current_society_id()` | Platform | Returns the apartment the transaction works in; fails if none is set. Default for every `society_id` |
| `enable_society_isolation(table)` | Platform | Turns on row-level security and the `society_isolation` policy for an apartment table |
| `check_society_isolation()` | Platform | Runs at the end of every migration; fails if an apartment table has no policy or a view bypasses row-level security |
| `society_init_trigger` + `init_society_<module>()` | Platform, modules 3 – 6 | When a `societies` row is inserted: core modules on, `settings`, *Main gate*, `finance_settings`, `helpdesk_settings`, starting ticket categories |
| `set_updated_at()` | Platform | Keeps `updated_at` current on every table that has it |
| `audit_append_only()` | Platform | Refuses updates and deletes on `audit_logs` and `platform_audit_logs` (except a controlled DPDP redaction) |
| Access Control guardrail triggers | Access Control | Refuse module, role, permission and override combinations that break RULE-05, RULE-09, BR-12 or BR-13 |
| `apply_role_module_defaults()` | Access Control | Gives default roles their suggested modules when a module is first switched on |
| `recompute_flat_occupancy()` | Resident & Flat | Sets `flats.occupancy_status` from active stays unless overridden (FR-06) |
| `sync_resident_membership()` | Resident & Flat | Keeps each resident's `memberships` row in step with `residents` |
| `visits_use_pass()` | Visitor & Gate | Uses up a pass entry atomically, or refuses an invalid pass |
| `ensure_monthly_partitions()` | Platform | Creates monthly range partitions (+ `_default`) and revokes direct access on child partitions |
| `next_document_number()` / `allocate_document_numbers()` | Accounting | Gap-free numbers (single or batched block allocation) per apartment and financial year |
| `recompute_bill_payment()` + allocation triggers | Accounting | Keep `bills.amount_paid` and status in step with succeeded payments |
| `tickets_before()` / `tickets_after()` | Helpdesk | Ticket number, SLA due time, default assignee, status timestamps, timeline events |
| `helper_attendance_check()` | Vendor & Help | Only active helpers may enter |
| `amenity_bookings_check()` / `_defaults()` | Amenities | Booking rules and booking numbers |
| `normalise_registration()` + match triggers | Parking | One stored form for registration numbers; match movements and violations to resident vehicles |
| `slot_allotments_sync()` | Parking | Slot status follows its allotment |
| `poll_votes_check()` | Communication | Open polls only, eligible voters only, one vote per flat or resident |
| `maintenance_logs_advance()` | Facility & Utility | Moves a schedule's next due date after work is logged |
| `meter_readings_consumption()` | Facility & Utility | Consumption from the previous reading; refuses a lower reading unless it's a reset |
| `snapshot_daily_metrics()` | Reports | Nightly numbers for one apartment |

## 18. Growth and maintenance

- **Setting up:** `psql -d smartgate -v ON_ERROR_STOP=1 -f db/setup.sql` runs migrations 0 – 12 and the seed data ([DB.md §13](DB.md#13-setting-up-a-database)); verify with `psql -d smartgate -v ON_ERROR_STOP=1 -f db/tests/verify_all.sql`.
- **Adding a module or table:** follow the checklist in [DB.md §10](DB.md#10-changing-the-schema): new numbered migration, `society_id`, composite foreign keys, `enable_society_isolation`, `security_invoker` views, `check_society_isolation()`. Then add it to this document, to `modules` and `permissions` in the seed (for a switchable module), and to a module document in [modules/](modules/).
- **Fastest-growing tables** (all apartments together): `audit_logs`, `visits`, `vehicle_movements`, `notifications`, `helper_attendance`, `ticket_events`, `meter_readings`. Use **PostgreSQL declarative monthly range partitioning** from launch; `audit_logs` must be kept at least 3 years.
- **High-concurrency scaling (one single database):** Route reads, `v_platform_daily_metrics`, and `report_runs` to **PostgreSQL Read Replicas**; replace live 16-query `v_dashboard_today` scans with incremental `society_live_counters` + **Redis caching**; batch `next_document_number()` sequence allocation and high-volume notification/log inserts (see [ARCHITECTURE.md](ARCHITECTURE.md)).
- **Retention to confirm:** OTP codes (moved to Redis with 5-min TTL) and device tokens can be deleted; report files after 90 days (RA-3); `daily_metrics` 3 years (RA-2).
- **Background jobs** (notification sender, report scheduler, incremental metric rollups, lease reminders) process active apartments in batches on Read Replicas / worker queues, setting `app.society_id` per apartment write.

---

## Document History

| Version | Date | Author | Change |
| --- | --- | --- | --- |
| 1.0 | 22-11-2026 | Product team | First version: all 12 modules (Platform & Super Admin, Access Control and the ten business modules), 81 tables, ER diagrams, cross-module links and shared behaviour, from migrations 0 – 10 |
| 1.1 | 14-12-2026 | Architecture & Product team | Updated §18 Growth and maintenance and linked [ARCHITECTURE.md](ARCHITECTURE.md) for single-DB scaling (monthly partitioning, Read Replicas, Redis cache, incremental counters) |
