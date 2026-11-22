# Reports & Analytics — Database Design

**Module code:** `reports_analytics` · **Needs:** Resident & Flat · **Tables:** [db/migrations/0010_reports_analytics.sql](../../db/migrations/0010_reports_analytics.sql)
**Status:** Draft for client review · 15 November 2026 · Screens and user flows to follow

> No requirements document exists yet for this module. Assumptions are listed in §5.

## 1. What it covers

- **Live dashboard:** one row of today's headline numbers across all modules: occupancy, approvals pending, visitors today and inside, helpers inside, dues outstanding and overdue, collection this month, open and overdue complaints, bookings today, parking violations, overdue maintenance.
- **Trends:** a nightly job stores the headline numbers per day, so charts can show the last 30 days or 12 months without recalculating history.
- **Scheduled reports:** "email me the dues ageing every Monday" as Excel, PDF or CSV.
- **Super admin dashboard:** compares apartments by reading every apartment's daily numbers through `v_platform_daily_metrics`, the one view allowed to read across apartments (DB.md §3).

## 2. Tables

| Table | Where | Purpose | Rules the database enforces |
| --- | --- | --- | --- |
| `daily_metrics` | apartment | One number per metric per day, optionally per dimension (`block:A`) | Metric code format `area.name`; one value per day, metric and dimension |
| `report_schedules` | apartment | Regular reports | 1–50 recipients; next run time |
| `report_runs` | apartment | Every generated file | Succeeded needs a file; failed needs an error |
| `v_dashboard_today` (view) | apartment | Today's headline numbers | A module that's switched off just shows 0 |
| `snapshot_daily_metrics()` (function) | apartment | Writes today's numbers into `daily_metrics`; safe to re-run | Refuses to run as the owner role, where it would add up every apartment |
| `v_platform_daily_metrics` (view) | platform | Every apartment's whole-apartment numbers per day, with its code and name | Read-only; reads across apartments on purpose, so only super admin screens use it |

The PRD §13 reports (occupancy summary, resident summary, pending approvals, app adoption, move-in / move-out log, data completeness) are queries over the Resident & Flat tables and views; the other modules' reports are listed in their documents.

## 3. Permissions (defaults)

| Action | Admin | Accountant | Supervisor / Facility Mgr | Residents |
| --- | --- | --- | --- | --- |
| Open dashboards and reports | ✓ | ✓ | Permission allowed, not granted (module hidden for them by default) | Never |
| Download reports | ✓ | ✓ | As above | Never |
| Schedule reports | ✓ | ✓ | — | — |

**Locked rule:** residents can never be given society-wide reports.

## 4. Key flows

1. **Nightly (background job, per apartment):**
   - for each active apartment, set `app.society_id` and run `snapshot_daily_metrics()`;
   - process due `report_schedules` into `report_runs`, and email the files.
2. **Admin opens the dashboard (web):** tiles from `v_dashboard_today`, trend lines from `daily_metrics`.
3. **Super admin (platform portal):** compares apartments from `v_platform_daily_metrics` (collection rate, overdue complaints, occupancy).

## 5. Assumptions to confirm

| # | Assumption |
| --- | --- |
| RA-1 | Snapshot at 23:30 apartment time each night |
| RA-2 | `daily_metrics` kept for 3 years, like the audit log |
| RA-3 | Report files are kept for 90 days, then deleted from storage |
| RA-4 | Society admin may show the dashboard to supervisor or facility manager by switching on the module for those roles |
