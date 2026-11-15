# Vehicle & Parking — Database Design

**Module code:** `vehicle_parking` · **Needs:** Resident & Flat · **Tables:** [db/tenant/migrations/0007_vehicle_parking.sql](../../db/tenant/migrations/0007_vehicle_parking.sql)
**Status:** Draft for client review · 15 November 2026 · Screens and user flows to follow

> No requirements document exists yet for this module. Assumptions are listed in §5.

## 1. What it covers

- **Vehicles:** each flat's cars and bikes, with stickers and RC documents.
- **Parking slots:** allotted to flats (and optionally to a specific vehicle), with an optional monthly fee.
- **Gate log:** vehicles in and out, matched automatically to residents' vehicles or to a visitor's visit.
- **Violations:** wrong slot, no sticker, blocking, visitor overstay; can carry a fine bill.

## 2. Tables

| Table | Purpose | Rules the database enforces |
| --- | --- | --- |
| `parking_slots` | Each slot | Unique code; type car / bike / EV / visitor / accessible; status kept by trigger |
| `vehicles` | A flat's vehicle | Registration number stored in one form (upper case, no spaces: `KA01AB1234`); unique among active vehicles; unique sticker |
| `slot_allotments` | A slot given to a flat for a period | **One active allotment per slot**; blocked, inactive and visitor slots can't be allotted; slot status follows the allotment |
| `vehicle_movements` | In / out at the gate | Registration normalised and matched to a resident vehicle automatically; either a resident vehicle or a visit, not both |
| `parking_violations` | Reported problems | Matched to the vehicle automatically; resolving records who and when; optional fine bill |
| `v_vehicle_lookup` (view) | "Whose car is this?" for guards | Block, flat, sticker, allotted slot; **no mobile numbers** |

`normalise_registration()` is one function used everywhere, so "ka 01-ab 1234" typed at the gate finds `KA01AB1234`.

## 3. Permissions (defaults)

| Action | Admin | Supervisor | Guard | Owner / Tenant |
| --- | --- | --- | --- | --- |
| Manage slots and allotments | ✓ | ✓ | — | — |
| View slots and allotments | ✓ | ✓ | ✓ | Own flat |
| Register, edit, remove vehicles | ✓ | ✓ | — | Own flat |
| Look up vehicles | ✓ | ✓ | ✓ | Own flat |
| Log vehicles in / out | ✓ | ✓ | ✓ | — |
| Report violations | ✓ | ✓ | ✓ | — |
| View violations | ✓ | ✓ | ✓ | Own flat |
| Resolve violations | ✓ | ✓ | — | — |

## 4. Key flows

1. **Resident adds a car (mobile):** registration, type, make, colour, RC photo. The supervisor issues a sticker number.
2. **Supervisor allots a slot (web):** picks a free slot for the flat and, optionally, the car. The slot turns *allotted*.
3. **Gate (gate app):** the guard types or scans the number. The movement is logged and shows "Resident – A-302" or "Visitor – visit #…".
4. **Violation (gate app):** photo and number of a car in the wrong slot. The flat's residents are notified; the supervisor resolves it or raises a fine.

## 5. Assumptions to confirm

| # | Assumption |
| --- | --- |
| VP-1 | Number-plate recognition cameras are out of scope; the guard types or scans |
| VP-2 | Parking fees are billed monthly by Accounting from active allotments |
| VP-3 | Visitor slots are never allotted; they are used through Visitor & Gate |
| VP-4 | A flat can have more vehicles than slots |
