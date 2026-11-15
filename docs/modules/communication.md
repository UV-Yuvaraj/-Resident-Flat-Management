# Communication — Database Design

**Module code:** `communication` · **Needs:** Resident & Flat · **Tables:** [db/tenant/migrations/0008_communication.sql](../../db/tenant/migrations/0008_communication.sql)
**Status:** Draft for client review · 15 November 2026 · Screens and user flows to follow

> No requirements document exists yet for this module. Assumptions are listed in §5.

## 1. What it covers

- **Notices:** to everyone, or to chosen blocks, flats or roles (for example "all owners in Block B"). They can be pinned, scheduled, set to expire, and set to require "I have read this".
- **Polls:** one vote per flat or per resident. Eligible voters can be owners only, owners and tenants, or all residents. Votes can be anonymous, and results are shown always, after closing, or to admins only.
- **Society documents:** bye-laws, AGM minutes, circulars and forms, visible to residents, owners only, or staff.
- **Notification centre:** the one place **every module** writes its push, SMS, email and in-app messages. A worker sends them; the app shows the in-app list. Each person can switch kinds of message on or off per channel.

## 2. Tables

| Table | Purpose | Rules the database enforces |
| --- | --- | --- |
| `notices` | A notice | Scheduled needs a time; published needs a time; expiry after publishing |
| `notice_audiences` | Who a selected notice goes to | Each row is exactly one of: a block, a flat, a role |
| `notice_reads` | Who read or acknowledged | One row per person per notice |
| `polls`, `poll_options` | A poll and its choices | End after start |
| `poll_votes` | Votes | The option must belong to the poll; **only while open; only eligible voters**; one vote per flat or resident on single-choice polls, even if two family members tap at once |
| `v_poll_results` (view) | Votes per option | The API applies `results_visible` and anonymity |
| `society_documents` | Shared files | Visibility residents / owners / staff |
| `notifications` | Every message from every module | Failed needs an error; read needs a time; queue and unread indexes |
| `notification_preferences` | Per-person on/off by message kind and channel | — |

## 3. Permissions (defaults)

| Action | Admin | Accountant / Supervisor / Facility Mgr | Owner / Tenant / Family |
| --- | --- | --- | --- |
| Publish, edit, archive notices | ✓ | ✓ | — |
| Read notices | ✓ | ✓ | Those addressed to them |
| Create and run polls | ✓ | — | — |
| Vote | — | — | If eligible for that poll |
| Upload documents | ✓ | — | — |
| Read documents | ✓ | ✓ | By visibility |

## 4. Key flows

1. **Water shutdown notice (web):** the facility manager writes it, targets Block A, and schedules it for 6 pm. At 6 pm it publishes, and a `notifications` row is queued per resident; the worker sends the pushes.
2. **AGM poll (web → mobile):** the admin creates "Approve repainting budget?", one vote per flat, owners only. Owners vote in the app; a second vote from the same flat is refused.
3. **Notification centre (every module):** Visitor & Gate queues "visitor waiting" (high priority), Accounting queues "bill issued", and so on. The app's bell icon reads unread `in_app` rows.

## 5. Assumptions to confirm

| # | Assumption |
| --- | --- |
| CM-1 | SMS for notices only when the sender ticks it (emergencies), because SMS costs money and needs DLT templates |
| CM-2 | Notification tables exist in every apartment even if Communication is switched off, because other modules depend on them (DB.md D17) |
| CM-3 | Chat or discussion forums between residents are out of scope (PRD non-goal 3) |
| CM-4 | Notifications older than 90 days are deleted by a cleanup job, the one table where rows are removed. The job runs as the owner role, because apartment roles have no `DELETE` privilege |
