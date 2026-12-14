# Vehicle & Parking — Product Spec, Screens & User Flows

**Module code:** `vehicle_parking` · **Needs:** Resident & Flat · **Tables:** [db/migrations/0007_vehicle_parking.sql](../../db/migrations/0007_vehicle_parking.sql)
**Status:** Approved baseline · 14 December 2026

> Complete specification for resident vehicles, RFID/stickers, parking slot allotments, gate vehicle movement logs (partitioned monthly), parking violations & fines, ANPR hardware readiness, screens, API endpoints, and acceptance criteria.

---

## 1. What It Covers

- **Vehicles:** flat-registered cars, bikes, and EVs with normalized registration plates (`KA01AB1234`), sticker/RFID numbers, and RC document uploads.
- **Parking slots & allotments:** basement/stilt/covered/EV/visitor slots allotted to flats (and optionally specific vehicles) with optional monthly parking fees.
- **Gate movements:** high-speed in/out logs (`vehicle_movements`, partitioned monthly by `recorded_at`) matched automatically to resident vehicles or visitor `visits`.
- **Violations & fines:** guard-reported parking violations (`wrong_slot`, `no_sticker`, `blocking`, `visitor_overstay`) with photo proof and optional fine billing via Accounting.

---

## 2. Tables

| Table | Purpose | Rules enforced by the database |
| --- | --- | --- |
| `parking_slots` | Society parking bays | Unique code per society; type `car` / `bike` / `ev` / `visitor` / `accessible`; status synced by trigger |
| `vehicles` | Registered flat vehicles | `normalise_registration()` stores uppercase alphanumeric plate; unique active registration & sticker per society |
| `slot_allotments` | Slot assigned to a flat (and optional vehicle) | **One active allotment per slot**; visitor/blocked/inactive slots cannot be allotted |
| `vehicle_movements` | Gate in/out logs (partitioned monthly by `recorded_at`) | Auto-matched to resident `vehicles` or composite FK `(society_id, visit_id, visit_created_at)` to `visits` (never both) |
| `parking_violations` | Reported violations & resolution | Auto-matched to resident vehicle; resolving records resolver & timestamp; optional `fine_bill_id` |
| `v_vehicle_lookup` (view) | Guard registration lookup | Block, flat, sticker, allotted slot; **no mobile numbers** (`RULE-09`) |

---

## 3. Permissions (Defaults)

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

---

## 4. Screens

### Mobile App (Residents)
| Screen | What it does |
| --- | --- |
| My Vehicles & Parking | Registered vehicles, sticker numbers, allotted slots, entry/exit alerts |
| Register Vehicle | Plate number, type (car/bike/EV), make/model/colour, RC photo upload |
| Parking Violations | View violations & fine bills linked to my flat/vehicles |

### Mobile Gate App (Guard, Supervisor)
| Screen | What it does |
| --- | --- |
| Vehicle Lookup & Entry/Exit | Type or scan plate (`normalise_registration` matches Redis/SQLite offline cache in < 5 ms) → shows flat/slot or visitor → 1-tap In / Out |
| Report Violation | Snap photo, pick plate & violation type (`wrong_slot`, `blocking`, etc.) → instant alert to flat |

### Web Portal (Admin, Supervisor)
| Screen | What it does |
| --- | --- |
| Parking Map & Slots | Filter slots by block/level/type/status (free vs allotted vs visitor); bulk create slots |
| Allotments | Assign/end slot allotments with optional monthly fee |
| Vehicle Movements & Violations | Filter movement history, resolve/dismiss violations, issue fine bill (`fine_bill_id`) |

---

## 5. Step-by-Step User Flows

1. **Resident adds vehicle (mobile):** Submits plate `ka 01 ab 1234` + RC photo → stored normalized as `KA01AB1234` → supervisor assigns sticker/RFID tag and updates Redis/SQLite gate cache.
2. **Gate entry (guard or ANPR webhook):** Plate checked against Redis `vehicle:{society_id}:{reg}` (< 5 ms). Resident vehicle logs `direction = 'in'` and optionally triggers boom barrier pulse ([INTEGRATIONS.md §5](../INTEGRATIONS.md#5-gate-hardware--smart-infrastructure-wave-23)).
3. **Parking violation & fine (gate → web):** Guard uploads photo for wrong-slot parking → flat residents receive immediate push alert → Supervisor resolves with optional fine bill (`fine_bill_id`).

---

## 6. Notifications

| Event | Recipient | Channel |
| --- | --- | --- |
| Resident vehicle entered/exited gate (if opted in) | Vehicle owner / flat | Push |
| Parking violation reported against vehicle | Flat residents | Push, In-app |
| Fine bill issued for violation | Billing party | Push, SMS |

---

## 7. Confirmed Decisions

| # | Decision | Implementation |
| --- | --- | --- |
| VP-1 | Gate app supports manual/OCR scan in Wave 1; ANPR & RFID/FASTag webhooks connect to the same `vehicle_movements` endpoint in Wave 2–3 | [INTEGRATIONS.md §5](../INTEGRATIONS.md#5-gate-hardware--smart-infrastructure-wave-23) |
| VP-2 | Active `slot_allotments.monthly_fee` feeds automatically into monthly cycle draft billing | `accounting_finance` billing generator |
| VP-3 | Visitor slots are never allotted to flats; managed exclusively for `visits` | `slot_allotments` CHECK |
| VP-4 | Flats may register multiple vehicles beyond their allotted slot count; overflow/wrong-slot usage is policed via violations | `vehicles` + `parking_violations` |

---

## 8. API Endpoints (`/api/v1/societies/:societyId/parking`)

| Method | Path | Purpose | Role |
| --- | --- | --- | --- |
| GET/POST/PATCH | `/slots` / `/allotments` | Manage parking slots and flat allotments | Supervisor, Admin (Read: Guard, Resident) |
| GET/POST/PATCH/DELETE | `/vehicles` | Register or deactivate flat vehicles | Resident (`own_flat`), Supervisor, Admin |
| GET | `/vehicles/lookup?reg=...` | Guard registration lookup (`v_vehicle_lookup`, no mobiles) | Guard, Supervisor, Admin |
| POST/GET | `/movements` | Log or search gate vehicle movements (supports ANPR webhook) | Guard, Supervisor, Admin |
| GET/POST/PATCH | `/violations` / `/violations/:id/resolve` | Report violations and optionally generate fine bills | Guard (create), Supervisor, Admin (resolve) |

---

## 9. Acceptance Criteria

- [ ] Registration input in any case/spacing normalizes consistently (`ka 01-ab 1234` → `KA01AB1234`).
- [ ] Guard vehicle lookup never exposes resident mobile numbers (`v_vehicle_lookup`).
- [ ] Visitor vehicle movements link cleanly via composite FK `(society_id, visit_id, visit_created_at)` to partitioned `visits`.
- [ ] `vehicle_movements` writes to monthly partitions and supports idempotent offline/ANPR ingestion.
