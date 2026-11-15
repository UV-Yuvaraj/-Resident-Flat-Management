# Accounting & Finance — Tables and User Flows

**Module code:** `accounting_finance` · **Needs:** Resident & Flat · **Tables:** [db/tenant/migrations/0003_accounting_finance.sql](../../db/tenant/migrations/0003_accounting_finance.sql)
**Status:** Draft for client review · 15 November 2026

> No requirements document exists yet for this module. This design covers maintenance billing and collection, the part every society needs. Full double-entry bookkeeping (ledgers, balance sheet) is out of scope for this draft. Assumptions are listed in §8.

---

## 1. What it does

- **Charges:** the accountant sets up what flats pay each cycle. Each charge can be a fixed amount, a rate per sq ft, or an amount per flat type (1BHK, 2BHK …), with optional GST.
- **Billing cycle:** every month, bills are generated as drafts for every flat. The accountant reviews and **issues** them, and residents are notified.
- **Who gets the bill:** the flat's billing party (owner or tenant, FR-14) is copied onto each bill.
- **Payments:** residents pay in the app (UPI, card, netbanking through a payment gateway). The accountant records cash, cheque and bank transfers. Each payment gets a receipt number.
- **Dues:** what each flat owes, overdue bills, and late fees.
- **Expenses:** what the society pays out, approved by the society admin.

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
| `v_flat_dues` (view) | Billed, paid, outstanding, oldest due date per flat | — |
| `v_cycle_collection` (view) | Collection per cycle | — |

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
| Reports | Collection by cycle, dues ageing, expenses by category; export |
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

## 8. Assumptions to confirm

| # | Assumption |
| --- | --- |
| AF-1 | Billing is monthly by default; quarterly cycles are possible with the same tables |
| AF-2 | A flat's dues stay with the flat when the owner changes (FR-40) |
| AF-3 | When both owner and tenant can see a bill, either can pay it |
| AF-4 | Payment gateway to be chosen (for example Razorpay or Cashfree); only its order and payment IDs are stored, never card details |
| AF-5 | Opening balances from the old system are loaded as `opening_balance` bills |
| AF-6 | Late fee is applied by a nightly job after the grace days, as a change to the open bill |
| AF-7 | Full accounting (ledgers, bank reconciliation, balance sheet) is a later phase |
