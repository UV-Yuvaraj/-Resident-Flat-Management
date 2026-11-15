# Vendor & Domestic Help — Database Design

**Module code:** `vendor_help` · **Needs:** Resident & Flat · **Tables:** [db/tenant/migrations/0005_vendor_help.sql](../../db/tenant/migrations/0005_vendor_help.sql)
**Status:** Draft for client review · 15 November 2026 · Screens and user flows to follow

> No requirements document exists yet for this module. Assumptions are listed in §5.

## 1. What it covers

- **Daily help:** maids, cooks, drivers, nannies and others who work for one or more flats and enter every day with their own entry code. The flat decides who works for it; the security supervisor verifies and can block.
- **Attendance:** the guard marks each entry and exit, so the household sees when their help arrived and left.
- **Society vendors:** security agency, lift AMC, pest control, housekeeping, with their contracts and renewal dates. Facility & Utility links assets to these vendors.

## 2. Tables

| Table | Purpose | Rules the database enforces |
| --- | --- | --- |
| `helpers` | One helper | 6-digit `entry_code` unique among active helpers; police verification records who verified and when; blocking needs a reason; one live record per mobile |
| `helper_flats` | Which flats a helper works for, on which days and hours | One active link per helper per flat; days are 1 (Monday) to 7 (Sunday); end time after start |
| `helper_attendance` | Entry and exit at the gate | A helper can be inside only once at a time; only **active** helpers can enter (blocked or inactive are refused); exit after entry |
| `helper_reviews` | Residents' ratings | One rating (1–5) per resident per helper |
| `vendors` | Society service providers | Unique per name and service type; GSTIN format |
| `vendor_contracts` | Contracts with dates, amount, frequency, document | End on or after start; renewal reminder days |
| `v_helpers_inside` (view) | Helpers inside right now | — |

## 3. Permissions (defaults)

| Action | Admin | Supervisor | Guard | Facility Mgr | Owner / Tenant |
| --- | --- | --- | --- | --- | --- |
| Register, edit, remove helpers | ✓ | ✓ | — | — | Own flat |
| View helpers | ✓ | ✓ | ✓ | ✓ | Own flat |
| Verify (police) / block helpers | ✓ | ✓ | — | — | — |
| Mark entry and exit | ✓ | ✓ | ✓ | — | — |
| View attendance | ✓ | ✓ | ✓ | — | Own flat |
| Rate a helper | ✓ | — | — | — | Own flat |
| Manage vendors and contracts | ✓ | — | — | ✓ | — |
| View vendor directory | ✓ | ✓ | — | ✓ | ✓ |

## 4. Key flows

1. **Owner adds their maid (mobile):** name, mobile, photo, type, days and hours. The helper gets an entry code, and the supervisor sees a "verify" task.
2. **Morning at the gate (gate app):** the guard enters the code. If the helper is active, entry is logged, and the flats she works for that day get a push "Lakshmi has arrived".
3. **Supervisor blocks a helper (web):** with a reason. From then on, the gate app refuses entry.
4. **Contract renewal (web):** the facility manager sees contracts ending within their reminder window.

## 5. Assumptions to confirm

| # | Assumption |
| --- | --- |
| VH-1 | A helper can work for many flats; each flat adds them separately, but they keep one entry code |
| VH-2 | Police verification is recorded, not integrated with a police service (BRD out of scope) |
| VH-3 | Households are notified of arrival only on the helper's working days |
| VH-4 | Helper ID numbers follow the same rule as residents: encrypted, Aadhaar last 4 digits only |
