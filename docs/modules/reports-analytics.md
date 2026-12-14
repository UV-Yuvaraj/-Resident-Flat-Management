# Reports & Analytics — Database Design

**Module code:** `reports_analytics` · **Needs:** Resident & Flat · **Tables:** [0010_reports_analytics.sql](../../db/migrations/0010_reports_analytics.sql), [0011_scale_and_analytics.sql](../../db/migrations/0011_scale_and_analytics.sql)
**Status:** Draft for client review · 15 November 2026 · Screens and user flows to follow

> No requirements document exists yet for this module. Assumptions are listed in §5.

## 1. What it covers

- **Live dashboard:** one row of today's headline numbers across all modules: occupancy, approvals pending, visitors today and inside, helpers inside, dues outstanding and overdue, collection this month, open and overdue complaints, bookings today, parking violations, overdue maintenance. At scale, served from `society_live_counters` + Redis (< 5 ms) instead of live 16-table scans ([ARCHITECTURE.md §5](../ARCHITECTURE.md#5-real-time-analytics--comprehensive-reporting-module-12)).
- **Trends:** incremental hourly/daily rollups (`hourly_metrics`, `daily_metrics`) updated every 5–15 minutes for active societies (plus nightly reconciliation), so charts show real-time and 30-day / 12-month trends without recalculating raw history.
- **Scheduled & ad-hoc reports:** "email me the dues ageing every Monday" as Excel, PDF or CSV, generated asynchronously by background workers reading strictly from **PostgreSQL Read Replicas** and uploaded to object storage.
- **Super admin dashboard:** compares apartments via `v_platform_daily_metrics` and materialized platform summaries on **Read Replicas** (DB.md §3).

## 2. Tables

| Table | Where | Purpose | Rules the database enforces |
| --- | --- | --- | --- |
| `daily_metrics` | apartment | One number per metric per day, optionally per dimension (`block:A`) | Metric code format `area.name`; one value per day, metric and dimension |
| `society_live_counters` | apartment | Pre-computed today's headline numbers (1 row per society) | Updated incrementally via events/workers and cached in Redis for <5 ms dashboard loads |
| `hourly_metrics` | apartment | Intraday trend metrics updated every 5–15 minutes (partitioned monthly) | Enables real-time operational charts without waiting for nightly jobs |
| `mv_platform_daily_metrics` (mat. view) | platform | Concurrent-refreshable Super Admin summary across societies | Read from Read Replicas with zero blocking during refresh |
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

1. **Real-time & incremental (every 5–15 min + nightly reconciliation):**
   - update `society_live_counters` and Redis (`dash:today:{society_id}`) as domain events occur;
   - run incremental `hourly_metrics` / `daily_metrics` rollups for active societies, with nightly reconciliation at 23:30;
   - process due `report_schedules` into `report_runs` on **Read Replicas**, stream files to S3/GCS, and send presigned download links.
2. **Admin opens the dashboard (web):** instant tiles from Redis / `society_live_counters` (`v_dashboard_today` fallback), trend lines from `hourly_metrics` & `daily_metrics`.
3. **Super admin (platform portal):** compares apartments from `v_platform_daily_metrics` / materialized summaries on a **Read Replica** (collection rate, overdue complaints, occupancy).

## 5. Assumptions to confirm

| # | Assumption |
| --- | --- |
| RA-1 | Incremental rollups run every 5–15 min for active societies, with nightly reconciliation at 23:30 apartment time |
| RA-2 | `daily_metrics` kept for 3 years, like the audit log |
| RA-3 | Report files are kept for 90 days, then deleted from storage |
| RA-4 | Society admin may show the dashboard to supervisor or facility manager by switching on the module for those roles |
| RA-5 | All heavy analytics queries and `report_runs` exports execute against PostgreSQL Read Replicas, never the OLTP Primary |
