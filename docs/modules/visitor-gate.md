# Visitor & Gate Management — Tables and User Flows

**Module code:** `visitor_gate` · **Needs:** Resident & Flat · **Tables:** [db/tenant/migrations/0002_visitor_gate.sql](../../db/tenant/migrations/0002_visitor_gate.sql)
**Status:** Draft for client review · 15 November 2026

> No requirements document exists yet for this module. This design is a starting point drawn from how residential gate apps usually work. Every assumption is listed in §8 for the client to confirm.

---

## 1. What it does

Every person who comes to the gate is recorded, and the flat they visit decides whether they come in.

- **Pre-approved guests:** a resident creates a pass in the app and shares a 6-digit code. The guard checks the code and lets the guest in without calling anyone.
- **Walk-in visitors and deliveries:** the guard logs the visitor. The flat's residents get a push notification and choose **Let in**, **Deny**, or **Leave at gate** (for deliveries).
- **Entry and exit times** are recorded, so the gate always knows who is inside.
- **Blocked visitors** are refused at the gate.

Daily help (maids, drivers) and regular vendors belong to the **Vendor & Domestic Help** module, not this one.

## 2. Who uses it, and where

| Role | Web portal | Mobile app | Sees module by default |
| --- | --- | --- | --- |
| Society Admin | Visitor log, gates, blocklist, reports | — | Always |
| Security Supervisor | Visitor log, export, blocklist | Gate app | Yes |
| Guard | — | **Gate app** (phone or tablet at the gate) | Yes |
| Owner, Tenant, Family | Visitor history | **Approve visitors, create passes** | Yes |

## 3. Tables

| Table | Purpose | Key rules enforced by the database |
| --- | --- | --- |
| `gates` | Main gate, service gate … | Unique name. "Main gate" is created automatically |
| `visitor_passes` | Pre-approved guests | 6-digit `code` unique among active passes; valid for at most 30 days; `entries_used` ≤ `max_entries` |
| `visits` | Every arrival | `approval` and `status` must agree (no one is *inside* without approval); exit after entry; a decision records which resident made it |
| `blocked_visitors` | Visitors refused at the gate | One active block per mobile number |
| `v_visitors_inside` (view) | Who is inside right now | — |

**A pass can't be over-used.** When a guard logs a visit with a pass, a trigger checks that the pass is active, valid now, for the same flat and not used up. In the same step it adds one entry. The row is locked while this happens, so two guards at two gates can't both use the last entry.

### Visit lifecycle

```mermaid
stateDiagram-v2
    [*] --> waiting: guard logs visitor
    waiting --> inside: pass valid, or resident lets in
    waiting --> turned_away: resident denies, or no answer
    waiting --> left_at_gate: resident says leave at gate
    inside --> left: guard records exit
```

## 4. Permissions (defaults)

| Action | Admin | Supervisor | Guard | Owner / Tenant / Family |
| --- | --- | --- | --- | --- |
| Log a visitor, record entry and exit | ✓ | ✓ | ✓ | — |
| View visitor log | ✓ | ✓ | ✓ | Own flat |
| Let in / deny / leave at gate | ✓ | — | — | Own flat |
| Create or cancel a pass | ✓ | — | — | Own flat |
| Verify a pass | ✓ | ✓ | ✓ | Own flat |
| Manage gates | ✓ | — | — | — |
| Block / unblock a visitor | ✓ | ✓ | — | — |
| Export the visitor log | ✓ | ✓ | — | — |

**Locked rules:**
- Guards and supervisors can never approve a visitor on a flat's behalf.
- Only residents (and admins) create passes.

## 5. Screens

### Mobile: resident app

| Screen | What it does |
| --- | --- |
| Visitor request (full-screen alert) | Photo, name, purpose, company; buttons **Let in**, **Deny**, **Leave at gate** |
| Invite a guest | Name, mobile, guests, purpose, date and time window, single or multiple entry → code and QR to share |
| My passes | Active and past passes; cancel |
| Visitor history | Who came to my flat, when, and who let them in |

### Mobile: gate app (guard, supervisor)

| Screen | What it does |
| --- | --- |
| Gate home | Waiting visitors, people inside now, quick buttons |
| Enter code | Type or scan the pass code → shows guest and flat → **Let in** |
| New visitor | Photo, name, mobile, purpose, company, vehicle, flat → **Ask flat** |
| Waiting | Live status of each request; call the flat if no answer |
| Inside now | List with **Record exit** |
| Blocked warning | Shown when a blocked mobile number is entered |

### Web portal

| Screen | What it does |
| --- | --- |
| Visitor log | Filters by date, gate, flat, purpose, status; export |
| Gates | Add, rename, deactivate |
| Blocklist | Add or remove blocked numbers, with reason |
| Reports | Visitors per day, peak hours, average wait for approval |

## 6. User flows

### 6.1 Guest with a pass (resident mobile → guard mobile)

1. **Resident → Invite a guest:** enters name, date and time window, and number of entries. A `visitor_passes` row is created and the app shows a code and QR to share on WhatsApp or SMS.
2. **Guest arrives; guard → Enter code:** the app finds the active pass and shows the guest's name and flat.
3. **Guard → Let in:** a `visits` row is created (`pre_approved`, `inside`). The trigger uses up one entry of the pass.
4. **Resident** gets a push: "Ravi has arrived".
5. **Guest leaves; guard → Inside now → Record exit:** the visit becomes `left`.

### 6.2 Walk-in visitor or delivery (guard mobile → resident mobile)

1. **Guard → New visitor:** photo, name, mobile, purpose, company, flat. If the mobile number is blocked, the app warns and stops. Otherwise a `visits` row is created (`pending`, `waiting`).
2. **All active residents of the flat** get a full-screen push. The first one to answer decides.
3. **Resident answers:**
   - **Let in:** `approved`. The guard sees a green tick → **Let in** → `inside`.
   - **Deny:** `denied` → `turned_away`.
   - **Leave at gate:** for deliveries → `left_at_gate`.
4. **No answer within the time limit** (assumed 2 minutes): the guard can call the flat or mark `no_response` → `turned_away`.
5. **Exit:** as in 6.1.

### 6.3 Admin reviews the gate (web)

1. **Visitor log:** filter to yesterday at the main gate, and see everyone, who approved them, and how long they stayed.
2. **Blocklist → Add:** a mobile number and reason. From then on, the gate app warns guards about it.

## 7. Notifications

| Event | To | Channel |
| --- | --- | --- |
| Visitor waiting at the gate | Active residents of the flat | Full-screen push |
| Guest with a pass arrived | Resident who created the pass | Push |
| Visitor left | Resident who approved (optional) | Push |
| No answer after the time limit | Guard | In-app |

## 8. Assumptions to confirm

| # | Assumption |
| --- | --- |
| VG-1 | The first resident to answer decides; the others see "already answered by …" |
| VG-2 | No-answer time limit is 2 minutes before the guard can turn the visitor away |
| VG-3 | Pass codes are 6 digits, valid for at most 30 days |
| VG-4 | Visitor photos and mobile numbers are kept for 90 days, then removed (DPDP) |
| VG-5 | Gate app works on Android phones and tablets; offline logging is not in the first release |
| VG-6 | Daily help and regular vendors are handled by the Vendor & Domestic Help module |
