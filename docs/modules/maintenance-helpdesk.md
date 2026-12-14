# Maintenance & Helpdesk — Product Spec, Screens & User Flows

**Module code:** `maintenance_helpdesk` · **Needs:** Resident & Flat · **Tables:** [db/migrations/0004_maintenance_helpdesk.sql](../../db/migrations/0004_maintenance_helpdesk.sql)
**Status:** Approved baseline · 14 December 2026

> Complete specification for flat and common-area complaints, SLA tracking, internal staff notes, media attachments, resident ratings, API endpoints, and acceptance criteria.

---

## 1. What it does

Residents report problems in their flat or in common areas. Staff assign and fix them within a target time (SLA), and the resident confirms the fix or reopens the complaint.

- **Categories:** Plumbing, Electrical, Lift, Housekeeping, Security, Common area and Other are created by default. Each has a target time and an optional default assignee.
- **Assignment:** the Facility Manager (a new default role) or the admin assigns each complaint to a staff member.
- **Conversation:** replies and photos on the complaint, plus **internal notes** that residents never see.
- **Timeline:** every status change and reassignment is recorded automatically.
- **Feedback:** the resident rates the fix from 1 to 5.

## 2. Who uses it, and where

| Role | Web portal | Mobile app | Sees module by default |
| --- | --- | --- | --- |
| Society Admin | Everything, SLA reports | Complaints list | Always |
| **Facility Manager** (new default role) | Queue, assignment, categories, reports | **Work complaints on site** | Yes |
| Owner, Tenant | My complaints | **Raise, follow, confirm, rate** | Yes |
| Family member | — | Raise and follow | Yes |

The person who fixes the problem (a plumber, an electrician) can be a staff login with a custom role based on Facility Manager, or the Facility Manager can update the complaint for them.

## 3. Tables

| Table | Purpose | Key rules enforced by the database |
| --- | --- | --- |
| `helpdesk_settings` | One row: ticket prefix, auto-close days, reopen window | — |
| `ticket_categories` | Categories with SLA hours and default assignee | Unique name; SLA from 1 hour to 30 days |
| `tickets` | One complaint | Flat complaints need a flat, common-area ones don't; assigned statuses need an assignee; cancelling needs a reason; rating only after resolution |
| `ticket_events` | Timeline | Written automatically on every status or assignee change |
| `ticket_comments` | Replies and internal notes | `is_internal` notes are staff-only |
| `ticket_attachments` | Photos, PDFs, short videos | Images, PDF or MP4 only, up to 10 MB |
| `v_ticket_queue` (view) | Open complaints with an overdue flag | — |

**Set automatically on insert:**
- the ticket number (`TKT/2026-27/00017`), shared with the finance numbering;
- the due time, from the category's SLA;
- the assignee, from the category's default.

**Kept by trigger:** `assigned_at`, `resolved_at` and `closed_at`.

### Complaint lifecycle

```mermaid
stateDiagram-v2
    [*] --> open: resident raises
    open --> assigned: manager assigns
    assigned --> in_progress: staff starts work
    in_progress --> on_hold: waiting for parts
    on_hold --> in_progress
    in_progress --> resolved: staff marks fixed
    resolved --> closed: resident confirms, or auto-close
    resolved --> reopened: resident says not fixed
    reopened --> assigned
    open --> cancelled: resident or admin, with reason
```

## 4. Permissions (defaults)

| Action | Admin | Facility Manager | Owner / Tenant | Family |
| --- | --- | --- | --- | --- |
| Raise a complaint | ✓ | ✓ | Own flat | Own flat |
| View complaints | ✓ | ✓ | Own flat | Own flat |
| Update status / details | ✓ | ✓ | Own flat (confirm, reopen, rate) | — |
| Assign | ✓ | ✓ | — | — |
| Reply | ✓ | ✓ | Own flat | Own flat |
| Internal notes | ✓ | ✓ | **Never** | **Never** |
| Cancel | ✓ | — | Own flat | — |
| Categories and SLA | ✓ | ✓ | View | View |
| Export / SLA report | ✓ | ✓ | — | — |

**Locked rule:** residents can never be given access to internal notes (`tickets.view_full`).

## 5. Screens

### Mobile app (residents)

| Screen | What it does |
| --- | --- |
| Raise complaint | Category → my flat or common area → title, description, photos → submit |
| My complaints | Open and past, with status and due time |
| Complaint detail | Timeline, replies, **Confirm fixed**, **Reopen**, rating |

### Mobile app (facility manager, staff)

| Screen | What it does |
| --- | --- |
| My work | Complaints assigned to me, overdue first |
| Complaint detail | Flat and residents, photos, **Start**, **On hold**, **Resolved** with photo of the fix; internal note |

### Web portal (admin, facility manager)

| Screen | What it does |
| --- | --- |
| Helpdesk queue | Filters by status, category, block, assignee, overdue; bulk assign |
| Complaint detail | Same as mobile, plus reassign and change priority |
| Categories | Name, SLA hours, default assignee |
| Reports | Open vs closed, average resolution time, SLA met %, ratings by category and staff |
| Settings | Ticket prefix, auto-close days, reopen window |

## 6. User flows

### 6.1 Resident raises a complaint (mobile)

1. **Raise complaint:** Plumbing → my flat (A-302) → "Kitchen sink leaking" → two photos → submit.
2. A `tickets` row is created: number given, due in 48 hours (Plumbing SLA). If Plumbing has a default assignee, it is assigned at once.
3. **Facility Manager** gets a push: "New complaint TKT/2026-27/00017, due in 48 h".

### 6.2 Staff work the complaint (web → mobile)

1. **Facility Manager → Helpdesk queue → Assign** to the plumber (web or mobile).
2. **Plumber's app → My work → Start:** status becomes `in_progress`, and the resident is notified.
3. If parts are needed: **On hold** with an internal note "waiting for tap cartridge".
4. **Resolved,** with a photo of the fix. The resident gets a push to confirm.

### 6.3 Resident confirms or reopens (mobile)

1. **Confirm fixed** and rate it: the complaint becomes `closed`.
2. **Or Reopen** within 7 days ("still leaking"): the complaint becomes `reopened` and goes back to the assignee. The earlier rating is cleared.
3. **If the resident does nothing** for 3 days after resolution, a nightly job closes the complaint.

## 7. Notifications

| Event | To | Channel |
| --- | --- | --- |
| Complaint raised | Facility Manager, or the default assignee | Push |
| Assigned to you | Assignee | Push |
| Status changed (started, on hold, resolved) | Resident who raised it | Push |
| Reply added (not internal) | The other side | Push |
| Overdue (past SLA) | Facility Manager, Society Admin | Push, email |
| Reopened | Assignee, Facility Manager | Push |

## 8. Confirmed Decisions

| # | Decision | Implementation |
| --- | --- | --- |
| MH-1 | **Facility Manager** is included as a built-in default staff role (`DB.md D13`) | `db/seed.sql` |
| MH-2 | 7 starting categories (`Plumbing`, `Electrical`, `Lift`, `Housekeeping`, `Security`, `Common area`, `Other`) created per society | `init_society_helpdesk()` |
| MH-3 | Resolved tickets auto-close after **3 days** (`helpdesk_settings.auto_close_days`); residents may reopen within **7 days** (`reopen_window_days`) | `helpdesk_settings` + scheduled job |
| MH-4 | External AMC vendors do not require app logins; Facility Manager or staff log updates and link breakdown repairs in `maintenance_logs` | `tickets`, `maintenance_logs` |
| MH-5 | SLA deadlines (`due_at`) are calculated continuously around the clock | `tickets_before()` trigger |
| MH-6 | `ticket_events` uses monthly range partitioning to keep timeline queries fast at multi-year scale | `0004_maintenance_helpdesk.sql` |

## 9. API Endpoints (`/api/v1/societies/:societyId/helpdesk`)

| Method | Path | Purpose | Role |
| --- | --- | --- | --- |
| POST | `/tickets` | Raise flat or common-area complaint | Resident, Staff, Admin |
| GET | `/tickets` / `/tickets/:id` | List queue (`v_ticket_queue`) or ticket timeline | Resident (`own_flat`), Facility Mgr, Admin |
| PATCH | `/tickets/:id` | Assign, change status (`in_progress`, `on_hold`, `resolved`), confirm/reopen/rate | Staff / Resident (per state) |
| POST | `/tickets/:id/comments` | Add public reply or staff-only internal note | Resident (public), Staff (all) |
| POST | `/tickets/:id/attachments` | Request presigned upload URL for photos/PDF/MP4 (≤ 10 MB) | Resident, Staff |
| GET/POST/PATCH | `/categories` | Configure categories, SLA hours, default assignees | Facility Mgr, Admin |

## 10. Acceptance Criteria

- [ ] Creating a complaint auto-generates ticket number, SLA `due_at`, default assignee, and initial `ticket_events` row.
- [ ] Residents never receive `is_internal = true` comments in any API response (`tickets.view_full` guardrail).
- [ ] Reopening a resolved ticket within 7 days clears the prior rating and notifies the assignee and Facility Manager.
- [ ] Overdue tickets (`due_at < now()`) trigger SLA breach alerts and update `society_live_counters.tickets_overdue`.
