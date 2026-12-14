# SMART GATE — Product Strategy, Commercial Positioning & SaaS Monetization

**Product:** SMART GATE — Multi-Society Residential ERP Platform
**Document ID:** SG-STRAT
**Version:** 1.0
**Date:** 14 December 2026
**Status:** Approved baseline
**Related documents:** [README.md](README.md) · [BRD.md](BRD.md) · [PRD.md](PRD.md) · [ARCHITECTURE.md](ARCHITECTURE.md) · [INTEGRATIONS.md](INTEGRATIONS.md)

---

## 1. Commercial Positioning (Why Societies Switch to SMART GATE)

The residential society software market is crowded with ad-heavy gate apps and fragmented accounting tools. SMART GATE wins by combining **three concrete advantages** that incumbent apps struggle to match together:

| Differentiator | Customer Pain Solved | How SMART GATE Delivers |
| --- | --- | --- |
| **1. Zero-Lag Offline-First Gate** | Guard apps freeze in basement/gate cellular dead-zones, causing queues at peak hours | Guard tablets cache active passes, `v_guard_directory`, and `v_vehicle_lookup` locally in SQLite; Redis Lua verification responds in **< 5 ms** online and **0 ms** offline ([ARCHITECTURE.md §4](ARCHITECTURE.md#4-ultra-low-latency-caching--gate-engine)) |
| **2. Ad-Free, DPDP-Compliant Privacy** | Residents resent third-party spam, unmasked guard phone lists, and opaque data retention | Zero ad monetization; guards never see unmasked mobiles (`RULE-09`); strict DB row-level isolation; DPDP export and anonymization built into the schema |
| **3. True Double-Entry Accounting & Bank Reconciliation** | Treasurers hate basic billing apps that force them back to Tally/Excel for audits | Full Chart of Accounts, balanced `journal_entries`, Trial Balance, Income & Expense, Balance Sheet, bank statement UTR matching, and Tally XML export ([0012_accounting_ledger_and_saas.sql](../db/migrations/0012_accounting_ledger_and_saas.sql)) |

---

## 2. Go-To-Market Wedge & Phased Release Plan

Instead of shipping all 12 modules simultaneously before market validation, SMART GATE launches in **three tight commercial waves**:

| Wave | Modules Included | Target Buyer & Goal |
| --- | --- | --- |
| **Wave 1 — Core Wedge (MVP)** | `resident_flat` + `visitor_gate` + `accounting_finance` + `communication` + `reports_analytics` (live counters) | Pilot in 2–5 societies; nail gate speed (< 100 ms), UPI dues collection, double-entry books, and instant notices |
| **Wave 2 — Operations Suite** | `maintenance_helpdesk` + `vendor_help` + `vehicle_parking` | Upsell Growth tier: SLA complaint tracking, maid/cook attendance, parking allotments & violations |
| **Wave 3 — Township & Enterprise** | `amenities_booking` + `facility_utility` + Hardware ANPR/Boom-Barrier + Multi-Society BI | Target 1,000+ flat townships and property-management companies |

---

## 3. SaaS Packaging & Monetization (`plans`, `society_subscriptions`, `platform_invoices`)

SMART GATE monetizes strictly via **B2B SaaS subscriptions** paid by Resident Welfare Associations (RWAs), Builders, and Facility Management companies—never by selling resident data or showing in-app ads.

| Plan Code | Target Segment | Flat Cap | Base Monthly / Annual | Per-Flat Rate | Trial | Modules Enabled |
| --- | --- | --- | --- | --- | --- | --- |
| `starter` | Small apartments | ≤ 150 flats | ₹1,999 / ₹19,990 | ₹12 / flat | 14 days | Resident & Flat, Visitor & Gate, Communication |
| `growth` | Mid-size gated communities | ≤ 1,000 flats | ₹4,999 / ₹49,990 | ₹18 / flat | 14 days | Starter + Accounting, Helpdesk, Vendor & Help, Reports |
| `enterprise` | Mega townships & builders | Unlimited | ₹12,999 / ₹129,990 | ₹22 / flat | 30 days | All 10 business modules + priority SLA & custom roles |

### Subscription Lifecycle Rules
1. **Onboarding & Trial:** Creating a society creates a `trialing` row in `society_subscriptions` (`trial_ends_at = now() + trial_days`).
2. **Billing & GST Invoices:** At period start/renewal, the platform generates a `platform_invoices` row (18% GST) and notifies the Society Admin and Super Admin.
3. **Grace Period & Soft Suspension:** If an invoice remains unpaid 7 days past `due_date`, status moves to `past_due` (banner warning in portal). After 15 days overdue, `societies.status` moves to `suspended`: residents and admins retain **read-only access to export data/receipts**, while new bill generation and gate configuration changes pause until payment succeeds.
4. **Upgrade / Downgrade:** Upgrading switches on newly included `society_modules` immediately with prorated invoicing; downgrading hides modules cleanly without deleting historical data (`DB.md D11`).

---

## 4. Product Success Metrics (North Star & Pilot KPIs)

| Metric | Launch Target |
| --- | --- |
| Gate pass check-in time (guard tap → green screen) | **< 100 ms** online / **0 ms** offline |
| Walk-in visitor resident approval median time | **< 25 seconds** |
| Resident monthly active app rate (MAU / occupied flats) | **≥ 75%** within 60 days of onboarding |
| Online dues collection share (UPI / gateway vs cash/cheque) | **≥ 65%** within 3 billing cycles |
| Bank statement auto-reconciliation match rate | **≥ 85%** via UTR/amount matching |
| Cross-society data isolation defects | **0** (verified by automated RLS suite) |

---

## Document History

| Version | Date | Author | Change |
| --- | --- | --- | --- |
| 1.0 | 14-12-2026 | Product & Architecture team | Initial commercial strategy, MVP wedge, SaaS pricing/lifecycle, and pilot KPIs |
