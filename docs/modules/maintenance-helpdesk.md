# Maintenance & Helpdesk — Tables and User Flows

**Module code:** `maintenance_helpdesk` · **Needs:** Resident & Flat · **Tables:** [db/tenant/migrations/0004_maintenance_helpdesk.sql](../../db/tenant/migrations/0004_maintenance_helpdesk.sql)
**Status:** Draft for client review · 15 November 2026

> No requirements document exists yet for this module. Assumptions are listed in §8.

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

## 8. Assumptions to confirm

| # | Assumption |
| --- | --- |
| MH-1 | A new default staff role **Facility Manager** is added to work complaints (DB.md D13) |
| MH-2 | Default categories and SLA hours as listed in §1 |
| MH-3 | Complaints auto-close 3 days after resolution; residents can reopen for 7 days |
| MH-4 | External vendors are not logins in the first release; staff update complaints for them |
| MH-5 | SLA time runs around the clock (not only working hours) |
