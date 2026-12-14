# Communication — Product Spec, Screens & User Flows

**Module code:** `communication` · **Needs:** Resident & Flat · **Tables:** [db/migrations/0008_communication.sql](../../db/migrations/0008_communication.sql)
**Status:** Approved baseline · 14 December 2026

> Complete specification for targeted notices, polls/AGM voting, society documents, the cross-module notification centre (`notifications` partitioned monthly), user channel preferences, screens, API endpoints, and acceptance criteria.

---

## 1. What It Covers

- **Targeted notices:** broadcast to the whole society or target specific blocks, flats, or roles; supports pinning, scheduled publishing, expiry, attachments, and mandatory acknowledgement ("I have read this").
- **Polls & society voting:** configurable per-flat or per-resident voting, eligible voter rules (owners only / owners + tenants / all), single or multiple choice, anonymous mode, and controlled result visibility.
- **Document repository:** bye-laws, AGM minutes, circulars, and forms scoped by visibility (`residents`, `owners`, `staff`).
- **Unified notification centre:** single delivery & inbox backbone (`notifications`, partitioned monthly; `outbox_events` dispatched by worker fleet) used by **all 12 modules** (`DB.md D17`), respecting per-user `notification_preferences`.

---

## 2. Tables

| Table | Purpose | Rules enforced by the database |
| --- | --- | --- |
| `notices` | Society announcements | Scheduled needs `publish_at`; published needs `published_at`; `expires_at` after `published_at` |
| `notice_audiences` | Selected target audience | Exactly one of `block_id`, `flat_id`, or `role_code` per row |
| `notice_reads` | Read & acknowledgement tracking | One row per `(notice_id, user_id)` |
| `polls`, `poll_options` | Polls & choices | `ends_at > starts_at`; unique sort order per poll |
| `poll_votes` | Votes cast | Option belongs to poll; open polls only; eligible voters only; atomic 1-vote-per-flat/resident enforcement |
| `v_poll_results` (view) | Aggregated vote counts | API enforces `results_visible` & `is_anonymous` |
| `society_documents` | Shared repository | Visibility scoped to `residents` / `owners` / `staff` |
| `notifications` | Cross-module inbox & delivery log (partitioned monthly by `created_at`) | Failed needs `error`; read needs `read_at`; max 10 delivery attempts |
| `notification_preferences` | Per-user channel opt-in/out | One row per `(society_id, user_id, template, channel)` |

---

## 3. Permissions (Defaults)

| Action | Admin | Accountant / Supervisor / Facility Mgr | Owner / Tenant / Family |
| --- | --- | --- | --- |
| Publish, edit, archive notices | ✓ | ✓ | — |
| Read notices | ✓ | ✓ | Those addressed to them |
| Create and run polls | ✓ | — | — |
| Vote | — | — | If eligible for that poll |
| Upload documents | ✓ | — | — |
| Read documents | ✓ | ✓ | By visibility |

---

## 4. Screens

### Mobile App (Residents & Staff)
| Screen | What it does |
| --- | --- |
| Notice Board | Pinned & recent notices targeted to my flat/block/role; **Acknowledge** button when `requires_ack = true` |
| Polls | Active and closed polls; cast vote (`1 vote/flat` or `1 vote/resident`), view results per visibility setting |
| Society Documents | Categorized folders (Bye-laws, Minutes, Forms) with PDF preview/download |
| Notification Inbox & Preferences | Unified bell inbox across gate, bills, tickets, and notices; toggle Push/WhatsApp/SMS/Email per template |

### Web Portal (Admin & Staff)
| Screen | What it does |
| --- | --- |
| Notice Composer | Rich text, attachments, audience selector (All / Blocks / Flats / Roles), schedule time, emergency SMS toggle |
| Poll Manager | Configure eligibility, anonymity, single/multi-choice, schedule, view turnout & export results |
| Document Library | Upload files via presigned S3/GCS URL and manage visibility |

---

## 5. Step-by-Step User Flows

1. **Targeted scheduled notice:** Facility Manager writes "Tank cleaning Block A", targets `block_id = Block A`, schedules for 6:00 PM. Scheduler publishes at 6:00 PM and inserts `outbox_events` → notification workers batch-insert `notifications` and deliver Push/WhatsApp.
2. **AGM poll:** Admin creates "Approve lift modernization?" (`vote_per = 'flat'`, `voters = 'owners_only'`). First owner of Flat A-302 votes → second co-owner of A-302 is refused by database constraint/trigger.
3. **Cross-module notification preferences:** Resident turns off SMS for `bill_issued` in Preferences; system still keeps mandatory security/OTP alerts active while honoring opt-outs for promotional/non-critical channels.

---

## 6. Notifications

| Event | Recipient | Channel |
| --- | --- | --- |
| Notice published (or emergency flagged) | Targeted audience | Push, In-app (optional SMS / WhatsApp) |
| Poll opened / closing in 24 hours | Eligible voters who haven't voted | Push, In-app |
| New document uploaded | Eligible visibility group | In-app, Push |

---

## 7. Confirmed Decisions

| # | Decision | Implementation |
| --- | --- | --- |
| CM-1 | SMS for notices is opt-in per notice (DLT template required; emergencies only) to control messaging costs | `notices.send_sms` |
| CM-2 | `notifications` & `notification_preferences` remain active even if Communication module is hidden (`DB.md D17`) | Core cross-module dependency |
| CM-3 | Resident-to-resident open chat/forums remain out of scope (avoids moderation/spam liability) | Product scope boundary |
| CM-4 | Delivered `notifications` older than **90 days** are purged/detached via monthly partition cleanup | `0008_communication.sql` monthly partitions |

---

## 8. API Endpoints (`/api/v1/societies/:societyId/communication`)

| Method | Path | Purpose | Role |
| --- | --- | --- | --- |
| GET/POST/PATCH | `/notices` / `/notices/:id/acknowledge` | Manage, read, and acknowledge notices | Staff/Admin (write), Targeted users (read/ack) |
| GET/POST | `/polls` / `/polls/:id/vote` | Create polls, cast vote, view results | Admin (create), Eligible residents (vote) |
| GET/POST/DELETE | `/documents` | Upload and read society documents | Admin (write), Eligible roles (read) |
| GET/PATCH | `/notifications` / `/notifications/read-all` | Read personal notification inbox | All authenticated society members |
| GET/PUT | `/notification-preferences` | Update per-template channel preferences | All authenticated society members |

---

## 9. Acceptance Criteria

- [ ] Audience filtering ensures residents only see notices addressed to `all`, their `block_id`, `flat_id`, or `role_code`.
- [ ] Single-choice `vote_per = 'flat'` polls atomically block concurrent duplicate votes from the same flat.
- [ ] Notice publish fans out notifications asynchronously via `outbox_events` and batch-inserts into partitioned `notifications` without blocking the API response.
- [ ] `society_documents` enforces `owners_only` visibility against tenants and family members.
