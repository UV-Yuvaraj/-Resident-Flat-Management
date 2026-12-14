# SMART GATE — High-Scale Single-Database System Architecture

**Product:** SMART GATE — Multi-Society Residential ERP Platform
**Document ID:** SG-ARCH
**Version:** 1.0 (Draft)
**Date:** 14 December 2026
**Status:** For review
**Related documents:** [README.md](README.md) · [PRD.md](PRD.md) · [DB.md](DB.md) · [DATABASE.md](DATABASE.md) · [modules/reports-analytics.md](modules/reports-analytics.md)

> This document defines the **production system and software architecture** for scaling SMART GATE to **10M+ users** with **sub-50ms p95 latency**, **real-time analytics**, and **full reporting**, while preserving **one single logical PostgreSQL database (`smartgate`, schema `app`)** and all tenant-isolation guardrails defined in [DB.md](DB.md).

---

## Contents

- [1. Design Goals & Target SLAs](#1-design-goals--target-slas)
- [2. High-Level System Architecture](#2-high-level-system-architecture)
- [3. Single-Database Scaling Strategy](#3-single-database-scaling-strategy)
- [4. Ultra-Low Latency Caching & Gate Engine](#4-ultra-low-latency-caching--gate-engine)
- [5. Real-Time Analytics & Comprehensive Reporting (Module 12)](#5-real-time-analytics--comprehensive-reporting-module-12)
- [6. Software Architecture & Engineering Patterns](#6-software-architecture--engineering-patterns)
- [7. Security, Resilience & Compliance](#7-security-resilience--compliance)
- [8. Phased Rollout Roadmap](#8-phased-rollout-roadmap)
- [9. Planned SQL Migration Upgrades](#9-planned-sql-migration-upgrades)

---

## 1. Design Goals & Target SLAs

| Dimension | Baseline Plan ([PRD §11](PRD.md#11-non-functional-requirements)) | Upgraded Target (This Architecture) |
| --- | --- | --- |
| **User & Tenant Scale** | Hundreds of societies; up to 5,000 flats/society | **10M+ users** across **100K+ societies** on one unified logical database |
| **API Read Latency (p95)** | ≤ 2,000 ms | **≤ 50 ms** (≤ 5 ms for cached dashboards & permission checks) |
| **Gate Scan / Walk-in Approval** | Not specified | **≤ 100 ms** verification; **0 ms** offline guard mode with auto-sync |
| **Analytics Freshness** | Nightly snapshot at 23:30 (`snapshot_daily_metrics`) | **Real-time live counters** (< 1s) + **5–15 min incremental rollups** |
| **Database Topology** | 1 PostgreSQL instance | **1 single logical PostgreSQL database** (`1 Primary + N Read Replicas + PgBouncer`) |
| **Availability** | 99.5% monthly uptime | **99.99% multi-AZ availability** with automated failover |

### Core Architectural Constraint: One Logical Database
All 12 modules and 81 tables stay inside **one PostgreSQL database (`smartgate`, schema `app`)** with row-level security (`enable_society_isolation`), composite foreign keys `(society_id, x_id)`, and `smartgate_api` role enforcement. There is **no separate OLAP database** to maintain or keep in sync. Performance and concurrency are achieved by:
1. Keeping **90–95% of repetitive reads off the Primary** via Redis + Read Replicas.
2. Eliminating **row-level lock contention** and **live `COUNT(*)` / `SUM()` table scans**.
3. Partitioning high-velocity tables by time inside PostgreSQL.
4. Batching high-frequency background writes (notifications, movement logs, audit logs).

---

## 2. High-Level System Architecture

```mermaid
flowchart TB
    subgraph Clients["Clients (Mobile & Web)"]
        GAPP["Guard Tablet App<br/>(React Native + Offline SQLite)"]
        RAPP["Resident Mobile App<br/>(React Native)"]
        WAPP["Society & Super Admin Portal<br/>(Next.js SSR / Edge)"]
    end

    subgraph Edge["Edge & Real-Time Layer"]
        CDN["CDN / WAF / DDoS Shield<br/>(Static Assets, Presigned Reports)"]
        GW["API Gateway + Rate Limiter<br/>(JWT Verification, Per-Society Quotas)"]
        WS["Real-Time Push Hub<br/>(WebSockets + FCM / APNs)"]
    end

    subgraph Compute["Stateless Application & Worker Tier"]
        API["Modular API Cluster<br/>(Auth, Gate Engine, Core ERP, Finance)"]
        AGG["Metrics & Rollup Workers<br/>(Live Counters, Hourly/Daily Summaries)"]
        RPT["Export & Notification Workers<br/>(Streaming XLSX/PDF/CSV, SMS/Email/Push, Imports)"]
    end

    subgraph Memory["Ultra-Fast Memory Tier (< 5 ms)"]
        REDIS["Redis Cluster<br/>RBAC Permissions · OTP · Active Gate Passes<br/>Live Dashboard Cache · Sequence Batches · Queues"]
    end

    subgraph SingleDB["Single Logical PostgreSQL Database (smartgate · schema app)"]
        PGB["PgBouncer<br/>(Transaction Pooling)"]
        PRI["PostgreSQL Primary (Multi-AZ)<br/>Writes · ACID Finance · Partitioned Tables"]
        REP["PostgreSQL Read Replicas (1..N)<br/>Directory Searches · Report Runs · Super Admin BI"]
    end

    subgraph Storage["Object Storage"]
        OBJ["S3 / GCS<br/>(Report Files · Attachments · Archived Partitions)"]
    end

    Clients --> CDN --> GW
    Clients <--> WS
    GW --> API
    API <--> REDIS
    API -->|"Writes"| PGB --> PRI
    API -->|"Heavy Reads"| REP
    PRI -.->|"Streaming Replication"| REP
    API -->|"Async Jobs / Events"| REDIS
    REDIS --> AGG & RPT
    AGG -->|"Batched Upserts"| PGB
    RPT -->|"Read Queries"| REP
    RPT -->|"Multipart Upload"| OBJ
    WS <--> REDIS
    OBJ -->|"Presigned Download"| CDN
```

---

## 3. Single-Database Scaling Strategy

### 3.1 Read/Write Separation & Transaction Pooling
- **PgBouncer in Transaction Mode:** Every request runs inside `BEGIN; SELECT set_config('app.society_id', $1, true); ... COMMIT;` ([DB.md §3](DB.md#3-database-roles-and-isolation)). Because `true` scopes the setting to the transaction, PgBouncer safely multiplexes **100,000+ client connections** onto a tight pool of **300–500 PostgreSQL backend connections**.
- **Strict Read/Write Routing:**
  - **Primary Pool:** Mutations (`POST`/`PUT`/`PATCH`), financial transactions (`bills`, `payments`, `payment_allocations`), approvals (`resident_requests`), and strong-consistency reads immediately following a write.
  - **Read Replica Pool:** Directory lookups (`v_guard_directory`, `v_vehicle_lookup`), ticket queues (`v_ticket_queue`), dues views (`v_flat_dues`), trend charts (`daily_metrics`), Super Admin cross-society views (`v_platform_daily_metrics`), and all `report_runs`.

### 3.2 Declarative Partitioning of High-Growth Tables
Single flat tables slow down once indexes exceed RAM. The 7 highest-volume tables ([DATABASE.md §18](DATABASE.md#18-growth-and-maintenance)) must use **PostgreSQL Declarative Monthly Range Partitioning (`PARTITION BY RANGE (created_at)`)**:

| Table | Partition Key | Hot Window in RAM | Retention Policy |
| --- | --- | --- | --- |
| `visits` | `created_at` (monthly) | Current + prior month | Online 24 months; archive older partitions |
| `vehicle_movements` | `recorded_at` (monthly) | Current + prior month | Online 24 months; archive older partitions |
| `helper_attendance` | `entry_at` (monthly) | Current + prior month | Online 24 months; archive older partitions |
| `notifications` | `created_at` (monthly) | Current month | Purge/archive after 90 days |
| `audit_logs` | `created_at` (monthly) | Current + prior month | **Minimum 3 years** (PRD §11 / RULE-07) |
| `ticket_events` | `created_at` (monthly) | Current + prior month | Online 36 months |
| `meter_readings` | `reading_date` (yearly/monthly) | Current year | Online 5+ years |

- Use **`pg_partman`** (or scheduled maintenance jobs) to pre-create partitions 3 months ahead and detach/compress cold partitions to Object Storage without blocking live traffic.
- Add **BRIN indexes** on `(created_at)` for historical scan efficiency alongside composite B-tree indexes starting with `(society_id, ...)`.

### 3.3 Eliminating Write Locks & Disk I/O Bottlenecks
1. **Fixing `next_document_number()` Lock Contention ([0003_accounting_finance.sql](file:///c:/Users/ramki/Projects/resident-flat-management/db/migrations/0003_accounting_finance.sql)):**
   - Currently, every bill, receipt, ticket, and booking locks the single `number_sequences` row for `(society_id, kind, fiscal_year)` until commit.
   - **Upgrade:**
     - Reserve gap-free `number_sequences` **strictly for legal financial documents** (`bills` invoices and `payments` receipts).
     - For **bulk billing cycles**, pre-allocate a contiguous block (`last_number + N`) in one single update before generating rows.
     - For high-concurrency operational items (**`tickets`**, **`amenity_bookings`**), use **Redis atomic `INCR` counters** seeded from DB (or lock-free `society_id + sequence/ULID` identifiers) so concurrent submissions never serialize behind a row lock.
2. **Offloading Ephemeral Tables (`otp_challenges`, `import_job_rows`):**
   - Store active OTP challenges in **Redis with 5-minute TTL** (`otp:{mobile}:{purpose}`) so login bursts do not generate WAL disk writes in Postgres. Keep `otp_challenges` only if compliance auditing requires persisted metadata, or mark ephemeral staging tables (`import_job_rows`) `UNLOGGED`.
3. **Batched High-Volume Inserts:**
   - Buffer `notifications` and high-frequency operational logs (e.g., movement telemetry) in Redis Streams / worker queues and flush via multi-row `INSERT` or `COPY` in batches of 500–1,000 rows every 250ms—reducing WAL fsync overhead by **20x–50x**.

### 3.4 Optional Scale-Out Without Leaving One Logical Database
If write volume on a single PostgreSQL primary ever approaches hardware ceiling (e.g., >100K sustained writes/sec):
- Enable the **Citus** extension on the same PostgreSQL cluster and distribute the 64 apartment tables by `society_id` (co-located shards).
- Because **every** apartment table already carries `society_id` and composite foreign keys `(society_id, x_id)` ([DB.md §2](DB.md#2-design-principles)), your application still connects to **one logical PostgreSQL database** with zero SQL query rewrites.

---

## 4. Ultra-Low Latency Caching & Gate Engine

### 4.1 Multi-Tier Cache Matrix (L1 In-Process + L2 Redis)

| Data Set | Replaces / Accelerates | Storage & Key Pattern | Invalidation Strategy |
| --- | --- | --- | --- |
| **RBAC & Module Access** | 5 SQL views (`v_staff_modules`, `v_staff_permissions`, `v_resident_role_permissions`, `v_role_modules`) | L1 LRU (15s) + Redis `rbac:{user_id}:{society_id}` | Event-driven eviction via Redis Pub/Sub on any role/module/override update |
| **Society Settings & Modules** | `settings`, `society_modules`, `finance_settings` | L1 LRU (30s) + Redis `soc:cfg:{society_id}` | Event-driven eviction on config save |
| **Active 6-Digit Guest Passes** | `visitor_passes` lookup at gate | Redis `gate:pass:{society_id}:{code}` | TTL = `valid_until`; atomic Lua script checks & increments `entries_used` |
| **Blocked Visitors & Helpers** | `blocked_visitors`, `helpers.entry_code` | Redis Set `gate:blocked:{society_id}` | Updated immediately on block/unblock |
| **Guard Directory & Vehicles** | `v_guard_directory`, `v_vehicle_lookup` | Redis + Guard Tablet SQLite | Incremental delta sync via WebSocket |
| **Live Dashboard Counters** | `v_dashboard_today` (16 live scans) | Redis Hash `dash:today:{society_id}` | Updated in <1s by event/counter pipeline |

### 4.2 Gate Rush & Offline-First Execution Flow
1. **Pre-Approved Pass Scan (< 5 ms):** Guard scans QR / enters 6-digit code → API runs atomic Redis Lua script against `gate:pass:{society_id}:{code}` (validates expiry, `status`, `entries_used < max_entries`, and checks `gate:blocked:{society_id}`) → responds immediately to guard → persists `visits` row asynchronously/fast-path to Primary.
2. **Walk-In Visitor Approval (< 150 ms end-to-end):** Guard logs walk-in → Primary inserts `visits (status = 'pending')` → WebSocket Push Hub + FCM notifies all active residents of `flat_id` → first resident response updates `WHERE status = 'pending'` atomically → WebSocket notifies guard tablet instantly.
3. **Offline Guard Mode (0 ms network dependency):** Guard tablets maintain an encrypted local SQLite replica of active passes, `v_guard_directory` (masked mobiles only — RULE-09), `v_vehicle_lookup`, and active helpers. Gate entries generated offline queue with a client-generated UUID (`idempotency_key`) and sync automatically once connectivity returns.

---

## 5. Real-Time Analytics & Comprehensive Reporting (Module 12)

### 5.1 Replacing `v_dashboard_today` Live Scans with `society_live_counters`
Running 16 live `COUNT(*)`/`SUM()` queries on every dashboard open ([0010_reports_analytics.sql](file:///c:/Users/ramki/Projects/resident-flat-management/db/migrations/0010_reports_analytics.sql#L82-L107)) does not scale.

- **New Table (`society_live_counters`):** One row per `society_id` storing all headline metrics (`flats_total`, `flats_vacant`, `flats_rented`, `residents_active`, `approvals_pending`, `visitors_today`, `visitors_inside`, `helpers_inside`, `dues_outstanding`, `dues_overdue`, `collected_this_month`, `tickets_open`, `tickets_overdue`, `bookings_today`, `parking_violations_open`, `maintenance_overdue`, `updated_at`).
- **Update Mechanism:**
  - Lightweight domain-event consumer (or delta queue) increments/decrements counters continuously (`+1` visitor inside, `-1` visitor exit, `+amount` payment succeeded) and mirrors to Redis `dash:today:{society_id}`.
  - A periodic reconciliation job on a Read Replica re-verifies counters for active societies every 15–30 minutes (and rolls over daily/monthly counters at society midnight per `DB.md D18`) to guarantee 100% accuracy.

### 5.2 Complete Metrics & Rollup Pipeline (All 12 Modules)
Instead of running `snapshot_daily_metrics()` once at 23:30 across every society sequentially:
- **Incremental Rollup Jobs:** Aggregate only societies with new activity every **5–15 minutes** into `hourly_metrics` and `daily_metrics` (run on Read Replicas for reads, batched upsert to Primary).
- **Pre-Aggregated Materialized Views (on Read Replicas):** Refresh `CONCURRENTLY` for cross-module analytics without touching live user transactions.

| Domain | Key Metrics & Analytical Reports Supported |
| --- | --- |
| **Resident & Flat** | Occupancy rate by block/floor/flat type, move-in/move-out velocity, lease expiry pipeline (30/60/90 days), app adoption %, data completeness score |
| **Visitor & Gate** | Hourly/daily gate footfall heatmaps, peak-hour guard load, average walk-in approval turnaround time, delivery vs guest breakdown, overstay alerts |
| **Accounting & Finance** | Collection efficiency %, dues ageing buckets (`0–30`, `31–60`, `61–90`, `90+` days), payment channel mix (UPI/Card/Cheque/Cash), late-fee realization, expense breakdown by category |
| **Maintenance & Helpdesk** | Mean Time to Acknowledge (MTTA), Mean Time to Resolve (MTTR), SLA compliance & overdue rates by category/staff, reopen rate, resident satisfaction ratings |
| **Vendor & Domestic Help** | Helper daily attendance punctuality, active vs blocked helpers, vendor AMC expiry calendar, contract spend vs SLA |
| **Amenities & Parking** | Amenity slot utilization %, peak demand slots, revenue vs deposit tracking, parking slot occupancy %, violation hotspots & repeat offenders |
| **Communication** | Notice read & acknowledgement velocity, poll participation turnout, notification delivery/failure rate by channel (Push/SMS/Email) |
| **Facility & Utility** | Preventive maintenance completion %, asset breakdown frequency, flat/block water/electricity/DG consumption trends & anomaly flags |
| **Super Admin Platform** | Cross-society health via `v_platform_daily_metrics` (read from Read Replica / materialized summary): DAU/MAU, collection rate benchmarks, SLA benchmarks, plan utilization (`max_flats`) |

### 5.3 Scalable Report Export Engine (`report_runs`)
- Replace in-DB queue polling with **Redis/BullMQ (or Temporal) Report Workers** executing all SQL queries strictly against **Read Replicas**.
- Stream rows directly into **CSV / streaming XLSX / PDF** writers and upload via multipart stream to **S3/GCS** (never loading 100K+ rows into Node/worker RAM).
- Deliver a **presigned CDN URL** via WebSocket + email/push, with automatic 90-day object lifecycle deletion (matching [reports-analytics.md RA-3](file:///c:/Users/ramki/Projects/resident-flat-management/docs/modules/reports-analytics.md#L52)).
- Enforce **per-society export concurrency limits** so one large society generating an annual audit report cannot delay other societies' scheduled reports.

---

## 6. Software Architecture & Engineering Patterns

Organize the backend as a **NestJS Modular Monolith** running on **`@nestjs/platform-fastify` (`FastifyAdapter`)** with **`pg` / Kysely** (no heavy ORM on hot paths, keeping full control over `set_config('app.society_id', $1, true)` and PgBouncer transaction pooling), deployable as one unit on Day 1 and split selectively later—such as isolating the high-throughput Gate/WebSocket service:

```text
src/
├── gateway/                   # Auth JWT check, rate limiting, read/write DB routing
├── shared/
│   ├── tenant-context/        # withSocietyTx() -> membership check + set_config('app.society_id')
│   ├── rbac-cache/            # L1 + Redis permission bitmask / scope ('all' | 'own_flat' | 'self')
│   ├── outbox/                # Transactional outbox_events -> async worker dispatch
│   ├── idempotency/           # Idempotency-Key guard for payments, gate sync, bookings
│   └── db-pools/              # Primary Pool (PgBouncer) vs Read Replica Pool
├── ports/                     # Thin vendor-agnostic interfaces (zero third-party SDK imports in modules)
│   ├── payment-gateway.port   # createOrder, verifyWebhookSignature, refundPayment
│   ├── sms-gateway.port       # sendDltSms (OTP, alerts)
│   ├── whatsapp.port          # sendTemplateMessage (receipts, passes, notices)
│   ├── push.port              # sendWakeupPush (FCM / APNs)
│   ├── email.port             # sendTransactionalEmail (reports, GST invoices)
│   └── object-storage.port    # createPresignedPut, createPresignedGet, deleteObject (MinIO / S3 / GCS)
├── adapters/                  # Concrete swappable implementations (Razorpay/Cashfree, MSG91, Meta, FCM/APNs, SES, MinIO/S3)
├── modules/                   # 1-to-1 with Modules 1–12
│   ├── platform-access/
│   ├── resident-flat/
│   ├── visitor-gate/
│   ├── accounting-finance/
│   ├── maintenance-helpdesk/
│   ├── vendor-help/
│   ├── amenities-booking/
│   ├── vehicle-parking/
│   ├── communication/
│   ├── facility-utility/
│   └── reports-analytics/
└── workers/                   # Report generator, notifications, bulk imports, rollup aggregator
```

### Mandatory Code Patterns
1. **Single Tenant Context Wrapper (`withSocietyTx`):** No business query ever runs raw SQL without passing through the tenant wrapper that validates JWT + membership, checks RBAC permission/scope from cache, sets `app.society_id` via `set_config(..., true)`, and enforces `smartgate_api` role usage.
2. **Transactional Outbox (`outbox_events`):** Any action that triggers notifications, live counter updates, or cache invalidation writes an `outbox_events` row **inside the same PostgreSQL transaction** so data and side-effects never drift out of sync.
3. **Idempotency Keys:** Required on all payment webhooks, amenity bookings, bulk `import_jobs`, and offline guard sync events.
4. **Per-Society Rate Limiting (Noisy-Neighbor Guard):** Token-bucket limits at the API Gateway keyed by `(ip)`, `(user_id)`, and `(society_id)` for OTP requests, bulk imports, and heavy report generation.
5. **Ports & Adapters for External Pipes:** Business modules only call the 5 external pipe interfaces (`PaymentGatewayPort`, `SmsGatewayPort`, `WhatsAppGatewayPort`, `PushNotificationPort`, `EmailMailerPort`) plus `ObjectStoragePort` (`MinIO`/`S3`), never vendor SDKs directly. Concrete providers live in `src/adapters/` and can be swapped in one file with a mock/sandbox adapter for local testing ([INTEGRATIONS.md §1a](INTEGRATIONS.md#1a-provider-agnostic-adapter-interfaces)).
6. **Zero Heavy ORM on Hot Paths:** Use `pg` + Kysely typed SQL builders inside `withSocietyTx()` instead of TypeORM/Prisma, preserving PgBouncer transaction-mode compatibility, Read Replica routing, and sub-50 ms query latency.

---

## 7. Security, Resilience & Compliance

- **Data Isolation Defense-in-Depth:** Even if an application bug omits a `WHERE society_id = ...` clause, PostgreSQL RLS (`society_isolation`) and composite foreign keys `(society_id, x_id)` block cross-society leaks; `withSocietyTx` fails fast if `app.society_id` is unset.
- **Guard Privacy (RULE-09):** `v_guard_directory` and Redis/SQLite guard caches **never** store unmasked resident mobile numbers.
- **DPDP Act Compliance:** Encrypt `id_proof_number` at the application layer (envelope encryption via KMS), store only the last 4 digits of Aadhaar ([DB.md §9.10](file:///c:/Users/ramki/Projects/resident-flat-management/docs/DB.md#L345)), and propagate resident erasure/anonymization cleanly across `residents`, Redis caches, and `audit_logs` (via `app.audit_redaction`).
- **Multi-AZ High Availability:** Synchronous standby replica in a second Availability Zone for zero data loss (`RPO = 0`, `RTO < 30s`), plus continuous WAL archiving and point-in-time recovery (PITR).

---

## 8. Phased Rollout Roadmap

| Phase | Scale Milestone | What Changes |
| --- | --- | --- |
| **Phase 1: Production Foundation** | 0 – 500K users | Deploy Modular API + **1 Primary PostgreSQL + 1 Read Replica + PgBouncer** + **Redis** (OTP, RBAC cache, active passes, dashboard cache) + **BullMQ** workers. Implement `society_live_counters`, `outbox_events`, and monthly partitioning in migrations before launch. |
| **Phase 2: High Concurrency** | 500K – 3M users | Scale to **3–5 Read Replicas** (dedicated replica for `report_runs` & Super Admin BI), extract **Gate + WebSocket Push** into an independent auto-scaling service, enable **Guard Offline SQLite Sync**, and run 5-min incremental analytics rollups. |
| **Phase 3: Hyper-Scale (10M+ Users)** | 3M – 10M+ users | Upgrade hardware / enable **Citus inside the same logical PostgreSQL database** (co-located by `society_id`) if single-primary write ceiling is reached, add regional read replicas & CDN edge caching, and tune partition archiving to Object Storage. |

---

## 9. Implemented SQL Migration Upgrades

The database schema upgrades are implemented across [db/migrations/](../db/migrations/) and [db/setup.sql](../db/setup.sql):
1. **Monthly `PARTITION BY RANGE`** with `ensure_monthly_partitions()` for `audit_logs` ([0001](../db/migrations/0001_resident_flat.sql)), `visits` ([0002](../db/migrations/0002_visitor_gate.sql)), `ticket_events` ([0004](../db/migrations/0004_maintenance_helpdesk.sql)), `helper_attendance` ([0005](../db/migrations/0005_vendor_help.sql)), `vehicle_movements` ([0007](../db/migrations/0007_vehicle_parking.sql)), `notifications` ([0008](../db/migrations/0008_communication.sql)), `meter_readings` ([0009](../db/migrations/0009_facility_utility.sql)), plus `outbox_events` and `hourly_metrics` ([0011](../db/migrations/0011_scale_and_analytics.sql)).
2. **`society_live_counters` & `v_dashboard_live`** ([0011](../db/migrations/0011_scale_and_analytics.sql)): 1-row-per-society pre-aggregated counters updated via `apply_live_counter_deltas()` and reconciled via `refresh_society_live_counters()`.
3. **`outbox_events`** ([0011](../db/migrations/0011_scale_and_analytics.sql)): partitioned transactional outbox for reliable async notifications, cache invalidation, and counter updates.
4. **`hourly_metrics` & `mv_platform_daily_metrics`** ([0011](../db/migrations/0011_scale_and_analytics.sql)): intraday trend rollups (`snapshot_hourly_metrics()`) and concurrent-refreshable Super Admin materialized view.
5. **Lock & WAL optimizations**: `allocate_document_numbers()` batch allocator in [0003](../db/migrations/0003_accounting_finance.sql) and `UNLOGGED` staging for `import_job_rows` in [0001](../db/migrations/0001_resident_flat.sql).
6. **Double-entry accounting & SaaS billing** ([0012](../db/migrations/0012_accounting_ledger_and_saas.sql)): `ledger_accounts`, balanced `journal_entries` + `journal_lines`, `bank_statements` / `bank_statement_lines`, plus `society_subscriptions`, `platform_invoices`, and `platform_payments`.
7. **Automated DB verification suite**: [db/tests/verify_all.sql](../db/tests/verify_all.sql) validates RLS isolation, partitioned inserts, batch sequence allocation, and double-entry balance enforcement.

---

## Document History

| Version | Date | Author | Change |
| --- | --- | --- | --- |
| 1.0 | 14-12-2026 | Architecture & Product team | Initial high-scale single-database architecture plan: Read Replicas + PgBouncer, Redis caching, offline guard mode, monthly partitioning, `society_live_counters`, incremental analytics rollups, and phased rollout to 10M+ users |
| 1.1 | 14-12-2026 | Architecture & Product team | Added provider-agnostic Ports & Adapters layer (`src/ports/`, `src/adapters/`) for the 5 external pipes + object storage |
| 1.2 | 14-12-2026 | Architecture & Product team | Locked backend runtime stack to NestJS + FastifyAdapter (`@nestjs/platform-fastify`) + `pg`/Kysely |
