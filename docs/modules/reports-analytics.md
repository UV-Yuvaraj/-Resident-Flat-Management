# Reports & Analytics — Product Spec, Screens & User Flows

**Module code:** `reports_analytics` · **Needs:** Resident & Flat · **Tables:** [0010_reports_analytics.sql](../../db/migrations/0010_reports_analytics.sql), [0011_scale_and_analytics.sql](../../db/migrations/0011_scale_and_analytics.sql)
**Status:** Approved baseline · 14 December 2026

> Complete specification for real-time society dashboards (`society_live_counters` + Redis), intraday hourly and daily trend rollups, cross-module KPIs, scheduled & ad-hoc exports (`report_runs` on Read Replicas), Super Admin multi-society BI, screens, API endpoints, and acceptance criteria.

---

## 1. What It Covers

- **Instant live dashboard (< 5 ms):** headline KPIs across all modules served from `society_live_counters` (`v_dashboard_live`) + Redis cache (`dash:today:{society_id}`), updated via batched `outbox_events` deltas instead of 16 live table scans.
- **Intraday & historical trends:** `hourly_metrics` (partitioned monthly, updated every 5–15 min) and `daily_metrics` (3-year retention) power real-time and 30-day / 12-month charts without scanning raw operational tables.
- **Comprehensive cross-module reports:** Occupancy, Resident & Data Completeness, Visitor Peak-Hour Footfall, Dues Ageing (`0–30 / 31–60 / 61–90 / 90+`), Collection Efficiency, Trial Balance / P&L / Balance Sheet, Helpdesk SLA Compliance & MTTR, Utility Consumption & Anomalies, and Parking Violations.
- **Scheduled & streaming exports:** background workers run queries strictly against **PostgreSQL Read Replicas**, stream CSV/XLSX/PDF directly to S3/GCS, and deliver presigned download links (90-day retention).
- **Super Admin platform BI:** `mv_platform_daily_metrics` (concurrent-refreshable materialized view) & `v_platform_daily_metrics` compare collection rates, SLA compliance, active adoption, and plan usage across all societies.

---

## 2. Tables & Views

| Object | Scope | Purpose | Rules enforced by the database |
| --- | --- | --- | --- |
| `society_live_counters` | apartment | 1 row per society with 16 headline KPIs | Non-negative checks; reconciled via `refresh_society_live_counters()` |
| `hourly_metrics` | apartment | Intraday trend metrics (partitioned monthly) | `area.name` code check; unique `(society_id, metric_hour, metric_code, dimension)` |
| `daily_metrics` | apartment | Daily historical trend metrics (kept 3 years) | `area.name` code check; unique `(society_id, metric_date, metric_code, dimension)` |
| `outbox_events` | apartment | Transactional outbox (partitioned monthly) | Drives counter deltas, notifications & cache eviction |
| `report_schedules` | apartment | Automated recurring reports | 1–50 recipients; frequency `daily` / `weekly` / `monthly` |
| `report_runs` | apartment | Every generated report export | Succeeded requires `file_url`; failed requires `error` |
| `v_dashboard_live` (view) | apartment | O(1) dashboard read over `society_live_counters` | `security_invoker = true` |
| `v_dashboard_today` (view) | apartment | Reconciliation source view | `security_invoker = true` |
| `mv_platform_daily_metrics` (mat. view) | platform | Concurrent-refreshable Super Admin BI summary | Read on Read Replicas; unique index for `REFRESH CONCURRENTLY` |

---

## 3. Permissions (Defaults)

| Action | Admin | Accountant | Supervisor / Facility Mgr | Residents |
| --- | --- | --- | --- | --- |
| Open dashboards and reports | ✓ | ✓ | Optional (admin-enabled) | **Never** |
| Download / export reports | ✓ | ✓ | Optional (admin-enabled) | **Never** |
| Schedule reports | ✓ | ✓ | — | **Never** |

**Locked rule:** residents can never access society-wide reports (`BR-13`).

---

## 4. Screens

### Web Portal (Admin, Accountant, Staff)
| Screen | What it does |
| --- | --- |
| Executive Dashboard | Instant KPI tiles (`v_dashboard_live`), intraday & 30-day trend charts (`hourly_metrics`, `daily_metrics`), action shortcuts |
| Analytics Explorer | Slice metrics by module, block, category, or date range (Finance Ageing, Gate Heatmaps, Helpdesk SLA, Utility Spikes) |
| Report Builder & Downloads | Pick report template, parameters, format (`xlsx` / `pdf` / `csv`), trigger export (`report_runs`), download via presigned URL |
| Scheduled Reports | Create/pause recurring weekly/monthly schedules with up to 50 recipient users |

### Super Admin Portal
| Screen | What it does |
| --- | --- |
| Platform BI & Health | Cross-society benchmarks from `mv_platform_daily_metrics` (collection %, overdue tickets, DAU/MAU, SaaS MRR/ARR & trial conversions) |

---

## 5. Step-by-Step User Flows

1. **Instant dashboard load (< 5 ms):** Admin opens portal → API reads Redis `dash:today:{society_id}` (fallback `v_dashboard_live`) + cached `hourly_metrics` / `daily_metrics` from Read Replica.
2. **On-demand large export:** Accountant requests 12-month Dues Ageing XLSX → API inserts `report_runs (status = 'queued')` and enqueues BullMQ job → worker queries Read Replica, streams XLSX directly to S3/GCS, updates `file_url`, and notifies via WebSocket + Email.
3. **Intraday & nightly rollups:** Every 10 minutes, worker runs `snapshot_hourly_metrics()` for active societies; at 23:30 society time, nightly job reconciles `refresh_society_live_counters()`, runs `snapshot_daily_metrics()`, and refreshes `mv_platform_daily_metrics CONCURRENTLY`.

---

## 6. Notifications

| Event | Recipient | Channel |
| --- | --- | --- |
| On-demand report ready | Requesting user | WebSocket, In-app, Push |
| Scheduled report delivered | Schedule recipients (1–50 users) | Email (presigned link), In-app |
| Report generation failed | Requesting user | In-app, Email |

---

## 7. Confirmed Decisions

| # | Decision | Implementation |
| --- | --- | --- |
| RA-1 | Incremental `hourly_metrics` rollups run every 5–15 min for active societies, with nightly reconciliation at 23:30 society time | `snapshot_hourly_metrics()`, `snapshot_daily_metrics()` |
| RA-2 | `daily_metrics` retained for **3 years**; `hourly_metrics` retained for **90 days** via monthly partition detachment | `0010` & `0011` migrations |
| RA-3 | Generated report files in S3/GCS auto-expire after **90 days** | Object storage lifecycle rule |
| RA-4 | Society Admin may grant dashboard visibility to Security Supervisor or Facility Manager via `society_role_modules` | `DB.md §4a` |
| RA-5 | All heavy analytics queries and `report_runs` exports run strictly on **PostgreSQL Read Replicas**, never the OLTP Primary | [ARCHITECTURE.md §3](../ARCHITECTURE.md#3-single-database-scaling-strategy) |

---

## 8. API Endpoints (`/api/v1/societies/:societyId/analytics`)

| Method | Path | Purpose | Role |
| --- | --- | --- | --- |
| GET | `/dashboard` | Instant headline KPIs (`dash:today` / `v_dashboard_live`) | Admin, Accountant, Enabled Staff |
| GET | `/metrics?code=...&from=...&to=...&granularity=hour\|day` | Trend series from `hourly_metrics` or `daily_metrics` | Admin, Accountant, Enabled Staff |
| POST/GET | `/reports/runs` / `/reports/runs/:id` | Trigger async export & get presigned download URL | Admin, Accountant |
| GET/POST/PATCH/DELETE | `/reports/schedules` | Manage recurring report schedules | Admin, Accountant |
| GET | `/api/v1/platform/analytics/societies` | Super Admin cross-society BI (`mv_platform_daily_metrics`) | Super Admin only |

---

## 9. Acceptance Criteria

- [ ] Dashboard endpoint returns within **5 ms** (Redis hit) / **15 ms** (`v_dashboard_live` Read Replica) without scanning operational tables.
- [ ] `report_runs` queries run exclusively on Read Replicas and stream large exports without buffering entire files in worker memory.
- [ ] Residents receive `403 Forbidden` on all society-wide analytics and report endpoints.
- [ ] `REFRESH MATERIALIZED VIEW CONCURRENTLY app.mv_platform_daily_metrics` completes without blocking Super Admin reads.
