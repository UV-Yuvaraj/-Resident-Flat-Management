# Amenities & Facility Booking — Product Spec, Screens & User Flows

**Module code:** `amenities_booking` · **Needs:** Resident & Flat · **Tables:** [db/migrations/0006_amenities_booking.sql](../../db/migrations/0006_amenities_booking.sql)
**Status:** Approved baseline · 14 December 2026

> Complete specification for clubhouse, party hall, gym, pool, courts, and guest room bookings, capacity locking, closures, fee billing, screens, API endpoints, and acceptance criteria.

---

## 1. What It Covers

Residents book society amenities in **time slots** (gym, badminton court, pool) or **whole days** (party hall, guest suite). Each amenity defines capacity, opening/closing hours, advance booking window, monthly limit per flat, fee, refundable deposit, rules, and optional staff approval. Fees bill automatically through Accounting & Finance.

---

## 2. Tables

| Table | Purpose | Rules enforced by the database |
| --- | --- | --- |
| `amenities` | Bookable facilities | Capacity `1` = exclusive (party hall); `> 1` = shared slots (gym); slot unit requires `slot_minutes`; close time after open time |
| `amenity_closures` | Maintenance or event blackouts | `ends_at > starts_at`; reason required |
| `amenity_bookings` | Resident reservations | Auto-generated `BKG/2026-27/00001` number; atomic trigger checks active status, hours, advance window, closures, concurrent capacity (row-locking `amenities`), and flat monthly cap; optional `bill_id` |

---

## 3. Permissions (Defaults)

| Action | Admin | Facility Mgr | Owner / Tenant / Family |
| --- | --- | --- | --- |
| Add, edit, close, deactivate amenities | ✓ | ✓ | — |
| View amenities and rules | ✓ | ✓ | ✓ |
| Book | ✓ | ✓ | Own flat |
| View bookings | ✓ | ✓ | Own flat |
| Cancel | ✓ | ✓ | Own flat |
| Approve / reject, mark completed or no-show | ✓ | ✓ | — |
| Export usage | ✓ | ✓ | — |

---

## 4. Screens

### Mobile App (Residents)
| Screen | What it does |
| --- | --- |
| Amenities Catalog | Cards showing capacity, timings, fee/deposit, rules, and "Book now" |
| Availability & Slot Picker | Date picker → live remaining capacity per slot/day; blocks maintenance closures |
| Booking Confirmation | Guest count, fee & deposit summary, accept rules → submit (`Idempotency-Key`) |
| My Bookings | Upcoming/past bookings, approval status, linked bill/payment button, Cancel |

### Web Portal & Mobile (Facility Manager, Admin)
| Screen | What it does |
| --- | --- |
| Amenity Setup | Create/edit capacity, slot duration, open/close times, advance days, monthly limit, fee & deposit |
| Approval Queue & Calendar | Day/week grid view, approve/reject pending hall bookings (reason required on reject), mark completed/no-show |
| Closures & Usage Reports | Schedule maintenance closures (lists impacted existing bookings) and export monthly utilization |

---

## 5. Step-by-Step User Flows

1. **Shared slot booking (gym/court):** Resident selects 7:00–8:00 AM slot. Trigger locks `amenities` row, confirms remaining capacity > 0 and monthly flat cap not reached, sets `status = 'confirmed'`, and creates an ad-hoc `bills` row if `fee > 0`.
2. **Exclusive facility with approval (party hall):** Resident books Saturday full day. Status starts as `pending`. Facility Manager approves → resident gets push + ad-hoc bill (`bill_id`).
3. **Maintenance closure:** Facility Manager blocks pool for cleaning. New bookings are refused; existing bookings appear for staff notification/cancellation.

---

## 6. Notifications

| Event | Recipient | Channel |
| --- | --- | --- |
| Booking confirmed or pending | Booking resident | Push, In-app |
| Booking approved / rejected (with reason) | Booking resident | Push, In-app |
| New booking awaiting approval | Facility Manager | Push, In-portal |
| Amenity closed / booking cancelled by staff | Affected residents | Push, SMS |

---

## 7. Confirmed Decisions

| # | Decision | Implementation |
| --- | --- | --- |
| AB-1 | All opening hours & daily limits evaluate in the society's timezone (`Asia/Kolkata` by default, `DB.md D18`) | API transaction `SET LOCAL TimeZone` |
| AB-2 | Booking fees create ad-hoc `bills` (`bill_id`); refundable deposits track via Accounting liability account (`2010 Security Deposits Payable`) | `amenity_bookings.bill_id` + `journal_entries` |
| AB-3 | Family members can book free/low-fee slots; societies can restrict paid/exclusive halls to owners & tenants via config | `society_modules.config` |
| AB-4 | Free cancellation allowed until `starts_at`; cancellation fee policies configurable in `society_modules.config` | `amenity_bookings` cancel API |

---

## 8. API Endpoints (`/api/v1/societies/:societyId/amenities`)

| Method | Path | Purpose | Role |
| --- | --- | --- | --- |
| GET/POST/PATCH | `/` | List, create, or configure amenities | Resident (read), Facility Mgr, Admin |
| GET | `/:id/availability?date=YYYY-MM-DD` | Get available slots/capacity excluding closures | Resident, Staff |
| POST/DELETE | `/:id/closures` | Schedule or remove maintenance closures | Facility Mgr, Admin |
| GET/POST | `/bookings` | List or create booking (`Idempotency-Key` supported) | Resident (`own_flat`), Facility Mgr, Admin |
| POST | `/bookings/:id/decide` \| `/cancel` | Approve/reject or cancel booking | Facility Mgr / Resident (`own_flat`) |

---

## 9. Acceptance Criteria

- [ ] Two concurrent residents booking the final slot cannot exceed `amenities.capacity`.
- [ ] Bookings overlapping `amenity_closures` or outside `open_time..close_time` are rejected by DB trigger.
- [ ] Exceeding `max_bookings_per_month` per flat is refused.
- [ ] Paid bookings generate a linked ad-hoc bill (`bills`) and post balanced accounting entries.
