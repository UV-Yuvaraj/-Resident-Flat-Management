# Accounting & Finance — Product Spec, Double-Entry Ledger & User Flows

**Module code:** `accounting_finance` · **Needs:** Resident & Flat · **Tables:** [db/migrations/0003_accounting_finance.sql](../../db/migrations/0003_accounting_finance.sql), [db/migrations/0012_accounting_ledger_and_saas.sql](../../db/migrations/0012_accounting_ledger_and_saas.sql)
**Status:** Approved baseline · 14 December 2026

> This specification covers **maintenance billing, online/offline collections, expenses, full double-entry bookkeeping (Chart of Accounts, balanced Journal Entries, Trial Balance, Income & Expense, Balance Sheet), bank statement reconciliation, and Tally XML export**.

---

## 1. What it does

- **Charges:** the accountant sets up what flats pay each cycle. Each charge can be a fixed amount, a rate per sq ft, or an amount per flat type (1BHK, 2BHK …), with optional GST.
- **Billing cycle:** every month, bills are generated as drafts for every flat. The accountant reviews and **issues** them, and residents are notified.
- **Who gets the bill:** the flat's billing party (owner or tenant, FR-14) is copied onto each bill.
- **Payments:** residents pay in the app (UPI, card, netbanking through a payment gateway). The accountant records cash, cheque and bank transfers. Each payment gets a receipt number.
- **Dues:** what each flat owes, overdue bills, and late fees.
- **Expenses:** what the society pays out, approved by the society admin.
- **Double-entry ledger & bank reconciliation:** automated journal postings on bills, receipts, late fees, and approved expenses; Trial Balance, Income & Expense, Balance Sheet, bank UTR matching, and Tally XML export.

## 2. Who uses it, and where

| Role | Web portal | Mobile app | Sees module by default |
| --- | --- | --- | --- |
| Society Admin | Everything; approves expenses | Dues summary | Always |
| Accountant | **Main tool:** charges, cycles, bills, payments, expenses, reports | — | Yes |
| Owner, Tenant | Bills and receipts | **See bills, pay, download receipts** | Yes |
| Family member | — | — | No (can be switched on per apartment) |

## 3. Tables

| Table | Purpose | Key rules enforced by the database |
| --- | --- | --- |
| `finance_settings` | One row: bill and receipt prefixes, GSTIN, late fee rule, grace days, online payments on/off | Percent late fee ≤ 100 |
| `number_sequences` + `next_document_number()` | Gap-free numbers per financial year: `INV/2026-27/00042` | One counter per kind per year, locked while used |
| `charge_heads` | Maintenance, sinking fund, water … | Fixed needs an amount; per sq ft needs a rate |
| `charge_head_rates` | Amount per flat type | One per charge and type |
| `billing_cycles` | A month (or quarter) of billing | One cycle per period; issued cycles record who issued them |
| `bills` | One bill per flat per cycle, or ad hoc, or opening balance | Total = subtotal + tax + late fee; paid ≤ total; one live bill per flat per cycle; cancelling needs a reason |
| `bill_lines` | Line items on a bill | Quantity > 0, amounts ≥ 0 |
| `payments` | Every payment, online or offline | Online needs a gateway order; offline needs the staff member who recorded it; a cheque needs its number; a succeeded payment has a receipt number |
| `payment_allocations` | Which bills a payment pays | Same flat; only issued bills; never more than the payment or the bill |
| `expenses` | Society spending | Approval needs an approver, **who can't be the person who entered it** |
| `ledger_accounts` | Society Chart of Accounts (13 system accounts seeded automatically) | Unique code & name per society; types `asset` / `liability` / `equity` / `income` / `expense` |
| `journal_entries`, `journal_lines` | Balanced double-entry vouchers | Database refuses posting unless `SUM(debit) = SUM(credit) > 0`; posted entries are immutable (use reversals) |
| `bank_statements`, `bank_statement_lines` | Uploaded bank statements & UTR matching | A matched line links to one `payment` or `expense` |
| `v_flat_dues`, `v_cycle_collection` (views) | Dues per flat and collection per cycle | — |
| `v_trial_balance`, `v_income_expense`, `v_balance_sheet` (views) | Live financial statements from posted journals | — |

**Bill status is calculated, not typed.** When a payment is applied, or a payment fails, bounces or is refunded, a trigger recalculates the bill's `amount_paid` and sets it to issued, partially paid or paid.

### Bill lifecycle

```mermaid
stateDiagram-v2
    [*] --> draft: cycle generated
    draft --> issued: accountant issues cycle
    draft --> cancelled
    issued --> partially_paid: part payment
    issued --> paid: full payment
    partially_paid --> paid
    issued --> cancelled: with reason
    paid --> partially_paid: payment refunded or bounced
```

## 4. Permissions (defaults)

| Action | Admin | Accountant | Owner / Tenant |
| --- | --- | --- | --- |
| Set up charges and rates | ✓ | ✓ | — |
| Generate, edit, issue, cancel bills | ✓ | ✓ | — |
| View bills | ✓ | ✓ | Own flat |
| Pay online | — | — | Own flat |
| Record offline payment | ✓ | ✓ | — |
| Refund / mark bounced | ✓ | ✓ | — |
| Record and edit expenses | ✓ | ✓ | — |
| Approve expenses | ✓ | — | — |
| Finance settings | ✓ (change) | View | — |
| Export | ✓ | ✓ | — |

**Locked rules:**
- Only finance staff can create or change bills.
- Only society admins approve spending.

## 5. Screens

### Web portal (accountant, admin)

| Screen | What it does |
| --- | --- |
| Finance dashboard | Billed vs collected this cycle, outstanding, overdue flats, recent payments |
| Charges | Charge heads with calculation, amount or rate, GST; rates per flat type |
| Billing cycles | Create a cycle → **Generate drafts** → review → **Issue** |
| Bill detail | Lines, payments applied, status; edit draft, add late fee, cancel |
| Record payment | Flat, amount, method, reference, date → apply to oldest bills first (editable) → receipt |
| Dues | Every flat with outstanding amount and age; send reminders |
| Expenses | Add with invoice photo; approval queue for the admin |
| Reports | Collection by cycle, dues ageing, expenses by category, **Trial Balance, Income & Expense, Balance Sheet, Tally XML export** |
| Ledger & Bank Reconciliation | Chart of Accounts, manual/reversal journal vouchers, upload bank CSV/MT940, auto-match UTRs against payments & expenses |
| Settings | Prefixes, GSTIN, late fee, grace days, online payments |

### Mobile app (owner, tenant)

| Screen | What it does |
| --- | --- |
| My dues | Outstanding total and each open bill |
| Bill detail | Lines, due date, **Pay now** |
| Pay | Payment gateway sheet (UPI, card, netbanking) → success or failure screen |
| Payment history | Receipts to view or share as PDF |

## 6. User flows

### 6.1 Monthly billing (accountant, web)

1. **Billing cycles → New cycle:** "December 2026", period, bill date, due date.
2. **Generate drafts:** for every active flat, a bill is created from the active charge heads. Per sq ft charges use `flats.area_sqft`; per type charges use `charge_head_rates`. Each bill gets a number from `next_document_number('bill', 'INV')`, and the billing party comes from the flat or the default in settings.
3. **Review:** the list shows flats with missing area or type as warnings. The accountant fixes the flat or edits the draft.
4. **Issue:** the cycle and its bills become `issued`. Owners and tenants (per billing party) get a push and SMS: "Your December bill of ₹3,450 is due on 10 Dec".

### 6.2 Resident pays (mobile)

1. **My dues → Bill → Pay now:** the app creates a `payments` row (`online`, `pending`) with a gateway order, and opens the gateway.
2. **Gateway confirms** (server-to-server webhook, never only the app's word): the payment becomes `succeeded` with a receipt number. It is applied to the bill, and the trigger marks the bill `paid`.
3. **Resident** sees the success screen and a receipt. The accountant sees it on the dashboard.
4. **If the gateway reports failure:** the payment becomes `failed` with the reason, and the bill stays unpaid.

### 6.3 Offline payment (accountant, web)

1. **Record payment:** flat A-302, ₹6,900, cheque 004512, dated 3 Dec.
2. **Apply:** the screen suggests the oldest open bills first. The accountant confirms the split.
3. **Save:** a receipt is created. If the cheque later bounces, **Mark bounced** with a reason, and the bills go back to unpaid automatically.

### 6.4 Expense approval (accountant → admin)

1. **Accountant → Expenses → Add:** "Security agency, November", ₹48,000, invoice photo.
2. **Admin → Expenses → Approval queue:** approve, or reject with a reason. The database refuses approval by the person who entered it.
3. **Accountant → Mark paid** with the payment reference.

## 7. Notifications

| Event | To | Channel |
| --- | --- | --- |
| Bill issued | Billing party of each flat | Push, SMS |
| Due in 3 days / overdue | Billing party | Push, SMS |
| Payment succeeded | Payer | Push, receipt in app |
| Payment failed / cheque bounced | Payer, accountant | Push |
| Expense waiting for approval | Society admin | Push, in-portal |

## 8. Confirmed Decisions

| # | Decision | Implementation |
| --- | --- | --- |
| AF-1 | Billing is monthly by default; quarterly/custom cycles supported on the same tables | `billing_cycles` |
| AF-2 | A flat's dues stay attached to the flat across ownership transfer (`FR-40`) | `bills.flat_id` + `v_flat_dues` |
| AF-3 | Either owner or tenant may view/pay open bills for their flat when enabled; default billing party is **owner** | `settings.default_billing_party` |
| AF-4 | Gateway integration via Razorpay/Cashfree HMAC-verified webhooks (server-to-server truth); never store raw card details | [INTEGRATIONS.md §2](../INTEGRATIONS.md#2-payment-gateways-resident-dues--platform-saas-billing) |
| AF-5 | Migrated opening balances are loaded via `opening_balance` bills and opening `journal_entries` | `bills.kind`, `journal_entries.source_type` |
| AF-6 | Nightly job applies late fees after `grace_days` and posts balanced `Dr Receivable / Cr Late Fee Income` journals | `finance_settings` + `journal_entries` |
| AF-7 | **Full double-entry accounting & bank reconciliation included in V1** (`ledger_accounts`, `journal_entries`, `bank_statements`, Tally XML export) | [0012_accounting_ledger_and_saas.sql](../../db/migrations/0012_accounting_ledger_and_saas.sql) |
| AF-8 | Bulk billing uses `allocate_document_numbers()` to eliminate row-lock contention on `number_sequences` | [0003_accounting_finance.sql](../../db/migrations/0003_accounting_finance.sql) |

## 9. API Endpoints (`/api/v1/societies/:societyId/finance`)

| Method | Path | Purpose | Role |
| --- | --- | --- | --- |
| GET/POST/PATCH | `/charges` | Manage charge heads & per-flat-type rates | Accountant, Admin |
| POST | `/cycles` / `/cycles/:id/generate` / `/cycles/:id/issue` | Create cycle, bulk-generate drafts, issue bills | Accountant, Admin |
| GET | `/bills` / `/bills/:id` / `/dues` | List bills, flat dues, and ageing | Accountant, Admin, Resident (`own_flat`) |
| POST | `/payments/orders` / `/payments/webhook` | Create gateway order & verify signed payment webhook | Resident (order), System (webhook) |
| POST | `/payments/offline` / `/payments/:id/refund` | Record cash/cheque/NEFT or mark bounced/refunded | Accountant, Admin |
| GET/POST/PATCH | `/expenses` / `/expenses/:id/approve` | Record and approve society expenses (no self-approval) | Accountant, Admin |
| GET/POST | `/ledger/accounts` / `/ledger/journals` / `/ledger/journals/:id/post` | Chart of Accounts & balanced journal posting | Accountant, Admin |
| GET | `/ledger/reports/trial-balance` \| `income-expense` \| `balance-sheet` \| `tally-xml` | Financial statements & Tally export | Accountant, Admin |
| POST/GET | `/reconciliation/statements` / `/reconciliation/auto-match` | Upload bank statement & auto-match UTRs | Accountant, Admin |

## 10. Acceptance Criteria

- [ ] Generating 5,000 cycle bills allocates `INV/...` numbers in a single batch (`allocate_document_numbers`) without lock timeouts.
- [ ] Payment webhooks are strictly idempotent; duplicate webhooks never double-credit a bill or post duplicate journals.
- [ ] Every issued bill, succeeded payment, refund, and approved expense posts a balanced `journal_entries` record (`SUM(debit) = SUM(credit)`).
- [ ] Unbalanced or post-dated line edits on `posted` journals are rejected at the database level.
- [ ] Bank statement auto-match reconciles ≥ 85% of exact UTR/amount rows automatically.
