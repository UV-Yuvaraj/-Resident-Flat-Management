# Vendor & Domestic Help — Product Spec, Screens & User Flows

**Module code:** `vendor_help` · **Needs:** Resident & Flat · **Tables:** [db/migrations/0005_vendor_help.sql](../../db/migrations/0005_vendor_help.sql)
**Status:** Approved baseline · 14 December 2026

> Complete specification for daily domestic help (maids, cooks, drivers, nannies), gate attendance tracking, resident ratings, and society service vendors & AMC contracts.

---

## 1. What It Covers

- **Daily help registry:** maids, cooks, drivers, nannies, and tutors who work across one or more flats and enter daily using a unique 6-digit `entry_code` (or biometric/QR badge).
- **Gate attendance:** guards log entry and exit (`helper_attendance`, partitioned monthly); households receive arrival pushes on scheduled working days.
- **Verification & blocking:** Security Supervisors record police verification and can block problematic helpers—immediately refusing gate entry across the entire society.
- **Society vendors & AMC contracts:** security, lift AMC, housekeeping, and pest control vendors with contract dates, amounts, billing frequency, and renewal reminders (consumed by Facility & Utility).

---

## 2. Tables

| Table | Purpose | Rules enforced by the database |
| --- | --- | --- |
| `helpers` | One helper per society | 6-digit `entry_code` unique among active helpers; police verification records verifier & date; blocking requires a reason; unique mobile |
| `helper_flats` | Flats a helper works for, with `work_days` (`1..7`) and hours | One active link per helper per flat; end date required when ended |
| `helper_attendance` | Entry and exit at the gate (partitioned monthly by `entry_at`) | Only `active` helpers may enter; atomic `FOR UPDATE` lock prevents concurrent double-entry while inside (`exit_at IS NULL`) |
| `helper_reviews` | Resident ratings (1–5) | One review per resident per helper |
| `vendors` | Society service providers | Unique per `(lower(name), lower(service_type))`; GSTIN format checked |
| `vendor_contracts` | Service contracts & AMC documents | End on or after start; `renewal_reminder_days` window |
| `v_helpers_inside` (view) | Helpers currently inside the society | `security_invoker = true` |

---

## 3. Permissions (Defaults)

| Action | Admin | Supervisor | Guard | Facility Mgr | Owner / Tenant |
| --- | --- | --- | --- | --- | --- |
| Register, edit, remove helpers | ✓ | ✓ | — | — | Own flat |
| View helpers | ✓ | ✓ | ✓ | ✓ | Own flat |
| Verify (police) / block helpers | ✓ | ✓ | — | — | — |
| Mark entry and exit | ✓ | ✓ | ✓ | — | — |
| View attendance | ✓ | ✓ | ✓ | — | Own flat |
| Rate a helper | ✓ | — | — | — | Own flat |
| Manage vendors and contracts | ✓ | — | — | ✓ | — |
| View vendor directory | ✓ | ✓ | ✓ | ✓ | ✓ |

---

## 4. Screens

### Mobile App (Residents)
| Screen | What it does |
| --- | --- |
| My Domestic Help | List helpers linked to my flat, live inside/outside status, working days & hours |
| Add / Link Helper | Search existing society helper by code/mobile or register a new helper with photo |
| Helper Profile & Attendance | Monthly attendance calendar, daily in/out timestamps, submit 1–5 star rating & review |
| Society Vendors | Read-only directory of approved service vendors (electricians, plumbers, AMC contacts) |

### Mobile Gate App (Guard, Supervisor)
| Screen | What it does |
| --- | --- |
| Helper Check-In / Out | Enter 6-digit `entry_code` or scan QR → verify active/unblocked status (works offline via cached helper list) → 1-tap Entry / Exit |
| Helpers Inside Now | Active list (`v_helpers_inside`) with gate, entry time, and **Record Exit** |

### Web Portal (Admin, Supervisor, Facility Manager)
| Screen | What it does |
| --- | --- |
| Helper Registry | Search, filter by police verification/status, view multi-flat assignments, block/unblock with reason |
| Verification Queue | Newly added helpers awaiting police verification document check |
| Vendors & Contracts | Manage vendors, upload contract PDFs, view upcoming renewals (`renewal_reminder_days`) |

---

## 5. Step-by-Step User Flows

1. **Owner registers/links a maid (mobile):** Enters name, mobile, photo, type, `work_days` (`[1,2,3,4,5,6]`), and time window. If new, a unique 6-digit `entry_code` is generated; Supervisor sees the helper in the verification queue.
2. **Morning gate entry (gate app):** Guard types/scans `entry_code`. `helper_attendance_check()` confirms `status = 'active'` and not already inside, records `entry_at`, increments `society_live_counters.helpers_inside`, and queues arrival push notifications via `outbox_events` to households scheduled for that day.
3. **Supervisor blocks a helper (web/mobile):** Sets `status = 'blocked'` with `blocked_reason`, immediately invalidating the Redis/SQLite gate cache so all gates refuse entry.
4. **Vendor contract renewal (web):** Daily reminder job scans `vendor_contracts` within `renewal_reminder_days` of `end_date` and notifies Facility Manager and Admin.

---

## 6. Notifications

| Event | Recipient | Channel |
| --- | --- | --- |
| Helper arrived at gate (on working day) | Active residents of linked flats | Push |
| Helper left society | Active residents of linked flats (optional preference) | Push |
| New helper added awaiting verification | Security Supervisor | In-portal, Push |
| Vendor contract expiring within reminder window | Facility Manager, Society Admin | Push, Email |

---

## 7. Confirmed Decisions

| # | Decision | Implementation |
| --- | --- | --- |
| VH-1 | A helper keeps **one society-wide profile and `entry_code`** even when working for multiple flats | `helpers` + `helper_flats` |
| VH-2 | Police verification status & proof are recorded manually by supervisors (external police API out of scope) | `helpers.police_verified`, `verified_on`, `verified_by` |
| VH-3 | Arrival pushes fire only for flats whose `work_days` include today's ISO weekday | `helper_flats.work_days` |
| VH-4 | Helper ID proofs follow the resident DPDP standard: encrypted storage, last 4 Aadhaar digits only | Application KMS + `helpers` |

---

## 8. API Endpoints (`/api/v1/societies/:societyId/vendor-help`)

| Method | Path | Purpose | Role |
| --- | --- | --- | --- |
| GET/POST/PATCH | `/helpers` | Search, register, or update helpers (including block/verify) | Resident (`own_flat`), Supervisor, Admin |
| POST/DELETE | `/helpers/:id/flats` | Link or unlink a helper to a flat with schedule | Resident (`own_flat`), Supervisor, Admin |
| POST | `/attendance/check-in` \| `/attendance/check-out` | Record gate entry/exit (`Idempotency-Key` supported) | Guard, Supervisor, Admin |
| GET | `/attendance` | Helper attendance history & currently inside list | Resident (`own_flat`), Guard, Supervisor, Admin |
| POST/GET | `/helpers/:id/reviews` | Rate a helper (1–5) and view reviews | Resident (`own_flat`), Admin |
| GET/POST/PATCH | `/vendors` / `/contracts` | Manage society vendors and AMC contracts | Facility Mgr, Admin |

---

## 9. Acceptance Criteria

- [ ] A blocked or inactive helper is refused gate entry both online and in offline guard cache.
- [ ] Concurrent entry requests for the same helper cannot create two open (`exit_at IS NULL`) attendance rows.
- [ ] Multi-flat helpers notify only flats scheduled for that weekday.
- [ ] `helper_attendance` partitions monthly by `entry_at` and updates `society_live_counters.helpers_inside`.
