# Resident & Flat Management — Screens and User Flows

**Module code:** `resident_flat` (core: always on) · **Tables:** [db/migrations/0001_resident_flat.sql](../../db/migrations/0001_resident_flat.sql) · **Requirements:** [PRD.md](../PRD.md), [BRD.md](../BRD.md)
**Status:** Approved baseline · 14 December 2026

This module's requirements, data model and permissions are already defined in the PRD and [DB.md](../DB.md). This page adds the **screens and step-by-step user flows** for the web portal and the mobile app, using the same requirement IDs.

---

## 1. Who uses it, and where

| Role | Web portal | Mobile app | Main jobs |
| --- | --- | --- | --- |
| Society Admin | Yes (main tool) | Yes (approvals on the go) | Set up blocks and flats, import, approve residents, move-outs |
| Accountant | Yes | — | Look up the billing party, export the directory |
| Security Supervisor, Guard | — | Yes (gate app) | Look up who lives in a flat (name, photo; mobile masked) |
| Facility Manager | Yes | Yes | Look up a flat's residents for a complaint |
| Owner, Tenant | Yes | Yes (main tool) | Join, manage household, add tenant, switch flats |
| Family member | — | Yes | Join through the owner or tenant, edit own profile |

## 2. Screens

### Web portal (admin and staff)

| Screen | What it shows | Requirement |
| --- | --- | --- |
| Society structure | Block and floor tree; flat grid coloured by occupancy, with counts | FR-01 – FR-07 |
| Block form / Flat form | Name, floors, basements; flat number, type, area, billing party, occupancy override | FR-01, FR-03, FR-14 |
| Generate flats | Floor range, flats per floor, numbering pattern, preview | FR-04 |
| Residents | Search (name, mobile, flat) and filters (block, type, status); export | FR-15, FR-16 |
| Resident profile | Details, linked flats and roles, household, history, audit trail | FR-17 |
| Approvals | Queue with the flat's current residents and conflict warnings | FR-35 – FR-38 |
| Import | Template download, upload, preview (ready / warning / error), confirm, history | FR-24 – FR-30 |
| Move-out / Ownership change | Pick the people, set the date, preview what changes | FR-39 – FR-41 |
| Settings | Family auto-approve, default billing party, tenant ID proof, lease reminder days | §16 |
| Module access | Which switched-on modules each role sees (admin only) | DB.md §4a |

### Mobile app

| Screen | Who | What it does |
| --- | --- | --- |
| Login | Everyone | Mobile number → OTP |
| Choose apartment | Anyone in more than one | Picker from their memberships |
| Join request | New resident | Apartment → block → flat → role (owner / tenant) → submit |
| Request status | New resident | Pending, approved, rejected (with reason), more info needed |
| Home | Residents | Flat switcher, household summary, shortcuts to enabled modules |
| My household | Owner, Tenant | Members, add family, add tenant (owner), record move-out (owner) |
| My profile | Everyone | Photo, email, emergency contact; change mobile with OTP |
| Flat lookup | Guard, Supervisor | Search a flat → residents' names and photos, masked mobiles |
| Approvals | Society Admin | Same queue as the web, approve or reject in one tap |

## 3. User flows

### 3.1 New resident joins (mobile) — FR-32 to FR-37

1. **Login:** the resident enters their mobile number and the 6-digit OTP.
2. **No membership yet:** the app opens **Join request**. They pick apartment, block, flat and role, and add their move-in date if they are a tenant.
3. **Submit:** a `residents` row (pending) and a `resident_requests` row (pending) are created. The app shows **Request status: Pending**.
4. **Admin (web or mobile):** the request appears in **Approvals**, with the flat's current residents and any warning (for example "this flat already has an active tenant").
5. **Decision:**
   - **Approve:** the flat link is created, the resident becomes active, and they get a push and an SMS. Next time they open the app they land on **Home**.
   - **Reject:** a reason is required. The resident sees it and can apply again.
   - **More info:** the admin writes a note. The resident edits the request and resubmits.

### 3.2 Admin sets up a new apartment (web) — FR-01 to FR-07, FR-24 to FR-30

1. **Society structure → Add block:** name and number of floors. The floors are created automatically.
2. **Generate flats:** choose floors, flats per floor and a pattern such as `A-{floor}{nn}`. Preview, then create.
3. **Or Import:** download the template, fill it in, upload. The preview shows ready, warning and error rows. **Import valid rows** runs, and the error report can be downloaded.
4. Optional: **Send app invitations** by SMS to imported residents.
5. The flat grid now shows occupancy for every flat.

### 3.3 Owner adds family and a tenant (mobile) — FR-18, FR-19, FR-21

1. **My household → Add family member:** name, relationship, optional mobile and photo. The member is active at once if the apartment's family auto-approve setting is on; otherwise the admin approves.
2. **My household → Add tenant:** name, mobile, move-in date, optional lease end. The tenant gets an SMS invite, and the admin gets an approval request.
3. **After approval,** the flat shows as **Rented**, and the tenant can log in and add their own family.

### 3.4 Tenant moves out (mobile or web) — FR-39 to FR-41

1. The owner (in **My household**) or the admin (in **Move-out**) picks the tenant, then **Record move-out** with a date.
2. A preview lists everyone affected: the tenant and their family.
3. **Confirm:** their links are closed, their app access to the flat ends, the primary contact goes back to the owner, and the flat becomes owner-occupied or vacant.

### 3.5 Guard looks up a flat (mobile gate app) — RULE-09

1. **Flat lookup:** the guard types or picks the block and flat.
2. The app shows the residents' names, photos and roles. Mobile numbers are masked (`XXXXXX3210`). The data comes from `v_guard_directory` only.

## 4. Notifications

As listed in PRD §12. No new ones.

## 5. Confirmed Rules & Decisions

All policy questions in [PRD §16](../PRD.md#16-resolved-decisions-formerly-open-questions) and [DB.md §12](../DB.md#12-design-decisions-to-confirm) are resolved (`D1–D19`):
- `settings.family_auto_approve = true`, `default_billing_party = 'owner'`, `tenant_id_proof_required = false`, `sms_invite_on_import = false` (all configurable per society).
- Society Admins may also create/manage society staff logins (`D8`) inside their own society.
- Guards see name, flat, photo, and masked mobile (`XXXXXX3210`) via `v_guard_directory` (`RULE-09`).
- `import_job_rows` uses `UNLOGGED` staging, and `audit_logs` uses monthly range partitioning (`ARCHITECTURE.md`).
