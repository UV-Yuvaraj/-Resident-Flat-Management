# Facility & Utility — Database Design

**Module code:** `facility_utility` · **Needs:** Resident & Flat · **Tables:** [db/tenant/migrations/0009_facility_utility.sql](../../db/tenant/migrations/0009_facility_utility.sql)
**Status:** Draft for client review · 15 November 2026 · Screens and user flows to follow

> No requirements document exists yet for this module. Assumptions are listed in §5.

## 1. What it covers

- **Assets:** lifts, generators, pumps, transformers, fire safety, CCTV, STP, solar and gym equipment, with warranty and AMC vendor.
- **Preventive maintenance:** recurring schedules with checklists. Logging the work moves the next due date forward automatically. A breakdown can link to a Helpdesk ticket, and its cost to an Accounting expense.
- **Meters and readings:** water, electricity, gas and DG backup, for each flat or for common areas. Consumption is calculated from the previous reading.
- **Tariffs:** slab rates for billing usage through Accounting.

## 2. Tables

| Table | Purpose | Rules the database enforces |
| --- | --- | --- |
| `assets` | Each asset | Unique code; warranty after installation |
| `maintenance_schedules` | "Monthly lift inspection" | Frequency from daily to yearly; checklist is a JSON list |
| `maintenance_logs` | Work done | Someone (staff or vendor) did it; preventive work belongs to a schedule; links to ticket and expense. **Logging it moves the schedule's next due date**, never backwards |
| `meters` | A meter | Flat meters need a flat, common meters don't; unique number per utility |
| `meter_readings` | A reading | One per meter per day; **consumption = (reading − previous) × multiplier**; a lower reading is refused unless marked as a meter reset; unbilled index for Accounting |
| `utility_tariffs` | Slab rates | Slab end after start; effective dates |
| `v_maintenance_due` (view) | What's due or overdue | — |
| `v_monthly_consumption` (view) | Usage per meter per month | — |

## 3. Permissions (defaults)

| Action | Admin | Facility Mgr | Supervisor / Guard | Owner / Tenant |
| --- | --- | --- | --- | --- |
| Manage assets | ✓ | ✓ | — | — |
| Schedules and maintenance logs | ✓ | ✓ | — | — |
| Manage meters | ✓ | ✓ | — | — |
| Enter readings | ✓ | ✓ | Permission exists, not granted (module hidden for them by default) | — |
| View meters and readings | ✓ | ✓ | — | Own flat |
| Set tariffs | ✓ | ✓ | — | — |
| View tariffs | ✓ | ✓ | — | ✓ |

## 4. Key flows

1. **Monthly lift service (mobile):** the facility manager opens "Due this week", ticks the checklist, adds the vendor's report and cost. The next due date moves one month on; the cost can be sent to Accounting as an expense.
2. **Breakdown:** a Helpdesk ticket "Lift 2 stuck" is resolved with a `maintenance_logs` row of type *breakdown* linked to the ticket.
3. **Water readings (mobile):** a staff member walks the meters and enters readings with photos. Consumption is calculated. A mistyped lower reading is refused.
4. **Water billing (web):** the accountant bills unbilled readings with the tariff slabs as bill lines, then links the readings to the bill.

## 5. Assumptions to confirm

| # | Assumption |
| --- | --- |
| FU-1 | Readings are entered by hand (with photo); smart-meter integration is a later phase |
| FU-2 | Readings are entered in date order; correcting an old reading recalculates the next one (API job) |
| FU-3 | Water is billed by consumption only where flats have their own meters; otherwise it stays in the maintenance charge |
| FU-4 | Guards could enter readings if the apartment shows this module to guards (permission exists, not granted by default) |
