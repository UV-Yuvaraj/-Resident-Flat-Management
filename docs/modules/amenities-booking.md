# Amenities & Facility Booking — Database Design

**Module code:** `amenities_booking` · **Needs:** Resident & Flat · **Tables:** [db/tenant/migrations/0006_amenities_booking.sql](../../db/tenant/migrations/0006_amenities_booking.sql)
**Status:** Draft for client review · 15 November 2026 · Screens and user flows to follow

> No requirements document exists yet for this module. Assumptions are listed in §5.

## 1. What it covers

Residents book the clubhouse, party hall, gym, pool, courts and guest rooms, in time slots or for whole days. Each amenity has its own capacity, timings, fee, deposit and rules. Some bookings need the facility manager's approval. A fee can be billed through Accounting & Finance.

## 2. Tables

| Table | Purpose | Rules the database enforces |
| --- | --- | --- |
| `amenities` | Each bookable place | Capacity 1 = one booking at a time (party hall); more = shared (gym); slot bookings need a slot length; closing time after opening |
| `amenity_closures` | Closed for maintenance or an event | End after start; reason required |
| `amenity_bookings` | One booking | Number `BKG/2026-27/00001` given automatically; status *pending* if the amenity needs approval; rejection needs a reason; optional `bill_id` for the fee |

**One trigger checks every new or moved booking:**
- the amenity is active and open at that time (slot bookings);
- the start is within the advance-booking window;
- the time doesn't overlap a closure;
- **capacity isn't exceeded at any moment of the booking**;
- the flat hasn't used up its monthly limit.

The amenity row is locked while this runs, so two residents can't both take the last place at the same moment.

## 3. Permissions (defaults)

| Action | Admin | Facility Mgr | Owner / Tenant / Family |
| --- | --- | --- | --- |
| Add, edit, close, deactivate amenities | ✓ | ✓ | — |
| View amenities and rules | ✓ | ✓ | ✓ |
| Book | ✓ | ✓ | Own flat |
| View bookings | ✓ | ✓ | Own flat |
| Cancel | ✓ | ✓ | Own flat |
| Approve / reject, mark completed or no-show | ✓ | ✓ | — |
| Export usage | ✓ | ✓ | — |

## 4. Key flows

1. **Resident books the party hall (mobile):** they pick a date and see the free times. On confirm, the trigger checks the rules; if the hall needs approval the booking waits as *pending*.
2. **Facility manager approves (web or mobile):** the resident is notified. If there is a fee, an ad hoc bill is created and linked through `bill_id`.
3. **Gym slot (mobile):** a 60-minute slot is booked while places remain. When it's full, the app shows "only 0 places left".
4. **Maintenance (web):** closing the pool for a day stops new bookings in that window. Existing bookings are listed so they can be cancelled with a message.

## 5. Assumptions to confirm

| # | Assumption |
| --- | --- |
| AB-1 | Times are checked in the apartment's time zone; the API sets `TimeZone = 'Asia/Kolkata'` for every request (DB.md D18) |
| AB-2 | Booking fees are billed as ad hoc bills; deposits are recorded but refunds are handled in Accounting |
| AB-3 | Family members can book; the app may limit high-fee amenities to owners and tenants |
| AB-4 | Cancelling is free until the start time; cancellation charges are a later phase |
