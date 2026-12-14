# Facility & Utility — Product Spec, Screens & User Flows

**Module code:** `facility_utility` · **Needs:** Resident & Flat · **Tables:** [db/migrations/0009_facility_utility.sql](../../db/migrations/0009_facility_utility.sql)
**Status:** Approved baseline · 14 December 2026

> Complete specification for society asset register, preventive maintenance checklists, breakdown linking, water/electricity/gas/DG meters, slab utility tariffs, consumption billing, screens, API endpoints, and acceptance criteria.

---

## 1. What It Covers

- **Asset registry:** lifts, generators, pumps, transformers, CCTV, STP, solar, and fire-safety equipment with serial numbers, warranty dates, and AMC vendor links (`vendors`).
- **Preventive maintenance:** daily-to-yearly schedules with JSON checklists; logging completed work automatically advances `next_due_on` and links breakdown repairs to Helpdesk `tickets` and Accounting `expenses`.
- **Utility meters & readings:** flat and common-area meters for water, electricity, gas, and DG backup; readings stored in monthly/date-partitioned `meter_readings` with automatic consumption calculation and reset handling.
- **Slab tariffs & billing:** tiered `utility_tariffs` billed directly into Accounting `bills` with unbilled reading tracking (`bill_id`).

---

## 2. Tables

| Table | Purpose | Rules enforced by the database |
| --- | --- | --- |
| `assets` | Society machinery & equipment | Unique `asset_code`; warranty after installation; links to `vendors` |
| `maintenance_schedules` | Recurring PM tasks | Valid frequency; JSON checklist array |
| `maintenance_logs` | Completed preventive/breakdown work | Performed by staff or vendor; advances `maintenance_schedules.next_due_on` forward only; links `ticket_id` & `expense_id` |
| `meters` | Flat or common utility meters | Unique meter number per utility; flat meters require `flat_id` |
| `meter_readings` | Meter readings (partitioned by `reading_date`) | One reading per meter per day; `consumption = (reading − prev) × multiplier`; lower reading refused unless `is_meter_reset = true` |
| `utility_tariffs` | Slab rate schedules | `slab_to > slab_from`; `effective_to >= effective_from` |
| `v_maintenance_due`, `v_monthly_consumption` (views) | Overdue PM tasks & monthly consumption summary | `security_invoker = true` |

---

## 3. Permissions (Defaults)

| Action | Admin | Facility Mgr | Supervisor / Guard | Owner / Tenant |
| --- | --- | --- | --- | --- |
| Manage assets | ✓ | ✓ | — | — |
| Schedules and maintenance logs | ✓ | ✓ | — | — |
| Manage meters | ✓ | ✓ | — | — |
| Enter readings | ✓ | ✓ | Optional (configurable per society) | — |
| View meters and readings | ✓ | ✓ | — | Own flat |
| Set tariffs | ✓ | ✓ | — | — |
| View tariffs | ✓ | ✓ | — | ✓ |

---

## 4. Screens

### Mobile App (Facility Manager & Staff)
| Screen | What it does |
| --- | --- |
| Maintenance Due | Today's & overdue checklists (`v_maintenance_due`) |
| Log Service Work | Tick JSON checklist items, upload vendor report photo, log cost (creates Accounting expense draft) |
| Meter Reading Walk | Select utility/block → enter reading + snap meter photo → instant consumption preview & anomaly warning |

### Mobile App (Residents)
| Screen | What it does |
| --- | --- |
| My Utility Usage | Monthly consumption charts (`v_monthly_consumption`), past readings, active tariff slabs |

### Web Portal (Facility Manager, Accountant, Admin)
| Screen | What it does |
| --- | --- |
| Asset Register | Filter by category/block/AMC expiry/warranty; view full service history & cost per asset |
| Tariff Setup | Configure tiered utility slabs & fixed charges with effective dates |
| Utility Billing Run | Preview unbilled `meter_readings` → compute slab charges → generate Accounting draft bills (`bill_id` linked) |

---

## 5. Step-by-Step User Flows

1. **Preventive maintenance completion:** Facility Manager opens overdue "Lift 1 Monthly Service", completes checklist, uploads invoice/photo, enters ₹4,500 cost. Database logs `maintenance_logs`, advances `next_due_on` by 1 month, and creates an `expenses` draft for Admin approval.
2. **Meter reading & anomaly guard:** Staff enters water meter reading with photo. `meter_readings_consumption()` calculates `(new - prev) * multiplier`. Lower reading is blocked unless marked `is_meter_reset = true`.
3. **Slab utility billing:** Accountant selects unbilled readings for November, previews slab calculations, and generates/attaches lines to cycle bills (`meter_readings.bill_id` updated atomically).

---

## 6. Notifications

| Event | Recipient | Channel |
| --- | --- | --- |
| Preventive maintenance due / overdue | Facility Manager, Admin | Push, In-portal |
| Asset warranty or AMC expiring in 30 days | Facility Manager, Admin | Push, Email |
| Abnormal consumption spike (> 2.5× rolling average) | Flat residents, Facility Manager | Push, In-app |

---

## 7. Confirmed Decisions

| # | Decision | Implementation |
| --- | --- | --- |
| FU-1 | Manual mobile readings with photo proof in Wave 1–2; smart IoT/AMR meter API ingestion supported via the same `meter_readings` endpoint in Wave 3 | `meter_readings` |
| FU-2 | Historical reading corrections trigger recalculation of subsequent unbilled readings for that meter in transaction order | API service + `meter_readings` |
| FU-3 | Consumption billing applies wherever flat meters exist; societies without flat meters continue fixed/sqft maintenance charges | `meters.scope = 'flat'` |
| FU-4 | Guards/supervisors can be granted `readings.create` per society via Module Access without code changes | `db/seed.sql` permissions |

---

## 8. API Endpoints (`/api/v1/societies/:societyId/facility`)

| Method | Path | Purpose | Role |
| --- | --- | --- | --- |
| GET/POST/PATCH | `/assets` / `/schedules` / `/maintenance-logs` | Manage assets, PM schedules, and log completed work | Facility Mgr, Admin |
| GET/POST/PATCH | `/meters` / `/tariffs` | Manage meters and slab tariff schedules | Facility Mgr, Admin (Read: Resident) |
| POST/GET | `/readings` | Submit meter reading with photo or view history | Staff (write), Resident (`own_flat` read) |
| POST | `/readings/bill` | Bill unbilled readings into Accounting cycle drafts | Accountant, Admin |

---

## 9. Acceptance Criteria

- [ ] Logging preventive maintenance advances `next_due_on` forward automatically.
- [ ] Entering a lower meter reading without `is_meter_reset = true` is rejected by the database.
- [ ] Unbilled readings linked to a generated bill (`bill_id` set) cannot be double-billed.
- [ ] `meter_readings` partitions cleanly by `reading_date` and powers `v_monthly_consumption`.
