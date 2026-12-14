# Visitor & Gate Management — Product Spec, Screens & User Flows

**Module code:** `visitor_gate` · **Needs:** Resident & Flat · **Tables:** [db/migrations/0002_visitor_gate.sql](../../db/migrations/0002_visitor_gate.sql)
**Status:** Approved baseline · 14 December 2026

> This specification defines the complete functional requirements, offline-first gate caching rules, screens, user flows, API endpoints, and acceptance criteria for **Visitor & Gate Management**.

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

## 8. Confirmed Decisions & Offline Gate Rules

| # | Decision | Enforcement |
| --- | --- | --- |
| VG-1 | First active resident of the flat to answer decides; sibling devices see "already answered by …" and dismiss immediately | Atomic `UPDATE visits ... WHERE approval = 'pending'` + WebSocket broadcast |
| VG-2 | Walk-in no-answer timeout is **2 minutes** (configurable per society), after which the guard may call or mark `no_response` → `turned_away` | Gate app timer + `visits.approval` |
| VG-3 | Pass codes are **6 digits**, valid for up to **30 days**; multi-entry passes decrement atomically via Redis Lua + `visits_use_pass()` | `visitor_passes` CHECK + trigger |
| VG-4 | Visitor photos expire after **90 days** via object storage lifecycle policy (DPDP compliance); visit metadata retained for security audit | S3/GCS lifecycle + `visits` monthly partitions |
| VG-5 | **Offline-first Gate Tablet Mode:** Guard app syncs active passes, `v_guard_directory`, and `blocked_visitors` into encrypted local SQLite so gate check-in runs in **0 ms** during network drops and reconciles via `idempotency_key` | Guard React Native SQLite + [ARCHITECTURE.md §4](../ARCHITECTURE.md#4-ultra-low-latency-caching--gate-engine) |
| VG-6 | Daily help and regular service vendors are managed in Vendor & Domestic Help (`helpers`, `helper_attendance`) | Module separation |

## 9. API Endpoints (`/api/v1/societies/:societyId/gate`)

| Method | Path | Purpose | Role |
| --- | --- | --- | --- |
| POST | `/passes` | Create 6-digit guest pass / QR | Resident, Admin |
| GET | `/passes` | List active & past passes (`own_flat` or `all`) | Resident, Admin, Guard |
| DELETE | `/passes/:id` | Cancel active pass | Resident, Admin |
| POST | `/passes/verify` | Verify code/QR (< 5 ms Redis Lua check) | Guard, Supervisor, Admin |
| POST | `/visits` | Log walk-in or pass entry (supports `Idempotency-Key` for offline sync) | Guard, Supervisor, Admin |
| POST | `/visits/:id/decide` | Let in, deny, or leave at gate | Resident, Admin |
| POST | `/visits/:id/exit` | Record visitor exit | Guard, Supervisor, Admin |
| GET | `/visits` | Filter visitor log (`status`, `gate_id`, `flat_id`, `date`) | Guard, Supervisor, Admin, Resident (`own_flat`) |
| GET/POST/DELETE | `/blocklist` | Manage blocked visitor mobiles | Supervisor, Admin (Read: Guard) |
| GET/POST/PATCH | `/gates` | Manage society gates | Admin |

## 10. Acceptance Criteria

- [ ] Pre-approved 6-digit pass entry verifies in **< 100 ms** online (and **0 ms** offline) and atomically prevents exceeding `max_entries`.
- [ ] Walk-in arrival pushes a real-time alert to all active residents of the flat; first decision locks out conflicting taps.
- [ ] Blocked mobile numbers trigger an immediate red warning and refuse entry.
- [ ] Guard tablets synchronize queued offline entries without duplicates once connectivity returns.
- [ ] `visits` writes to monthly partitions and updates `society_live_counters` (`visitors_today`, `visitors_inside`).
