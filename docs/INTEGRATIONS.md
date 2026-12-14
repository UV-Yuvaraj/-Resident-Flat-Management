# SMART GATE — External Integrations & Hardware Blueprint

**Product:** SMART GATE — Multi-Society Residential ERP Platform
**Document ID:** SG-INT
**Version:** 1.0
**Date:** 14 December 2026
**Status:** Approved baseline
**Related documents:** [README.md](README.md) · [ARCHITECTURE.md](ARCHITECTURE.md) · [DB.md](DB.md) · [PRODUCT_STRATEGY.md](PRODUCT_STRATEGY.md)

---

## 1. Integration Principles

1. **Webhook-First Truth:** Payment gateways, SMS delivery receipts, and hardware scans are confirmed via signed server-to-server webhooks—never solely by a client app redirect.
2. **Strict Idempotency:** Every external callback (`gateway_payment_id`, `utr_reference`, `hardware_event_id`) is deduplicated via Redis + database unique constraints so retries never duplicate receipts, entries, or ledger postings.
3. **Per-Society Credentials Where Needed:** Society payment settlement accounts (merchant IDs/sub-merchants) and optional DLT headers are isolated per `society_id`; platform credentials live in KMS/Secrets Manager.
4. **Never Block User Flows:** Outbound SMS, WhatsApp, email, and push deliveries run via `outbox_events` and worker queues with exponential backoff.
5. **Self-Hosted Everything Else:** Database (PostgreSQL + Read Replicas), caching/queues (Redis/Valkey + BullMQ), WebSockets, analytics, double-entry accounting, Tally XML, and object storage (MinIO S3-compatible or S3/GCS) run 100% on your own stack with zero third-party SaaS lock-in.

## 1a. Provider-Agnostic Adapter Interfaces

Each of the 5 regulated/OS external pipes (plus object storage) sits behind a tiny single-responsibility interface in `src/ports/`. Business modules depend **only** on the interface—never on Razorpay, MSG91, Meta, Firebase, or SES SDKs directly—so swapping a provider or using a local mock adapter in tests requires changing **one adapter file**:

| Port Interface | Minimal Contract | Swappable Adapters |
| --- | --- | --- |
| `PaymentGatewayPort` | `createOrder()`, `verifyWebhookSignature()`, `parseWebhookEvent()`, `refundPayment()` | `RazorpayAdapter`, `CashfreeAdapter`, `PayUAdapter`, `MockPaymentAdapter` |
| `SmsGatewayPort` | `sendDltSms(mobile, templateId, vars)` | `Msg91Adapter`, `KaleyraAdapter`, `AirtelIqAdapter`, `ConsoleSmsAdapter` |
| `WhatsAppGatewayPort` | `sendTemplate(mobile, templateName, params, mediaUrl?)` | `MetaCloudApiAdapter`, `GupshupAdapter`, `MockWhatsAppAdapter` |
| `PushNotificationPort` | `sendToTokens(tokens[], payload, priority)` | `FcmApnsAdapter` (FCM + APNs), `MockPushAdapter` |
| `EmailMailerPort` | `sendEmail(to[], subject, html, attachments?)` | `SesAdapter`, `PostmarkAdapter`, `SmtpRelayAdapter` |
| `ObjectStoragePort` | `createPresignedPut()`, `createPresignedGet()`, `deleteObject()` | `MinioAdapter` (self-hosted), `AwsS3Adapter`, `GcsAdapter` |

---

## 2. Payment Gateways (Resident Dues + Platform SaaS Billing)

| Flow | Provider Pattern | Security & Settlement |
| --- | --- | --- |
| **Resident Maintenance & Amenity Payments** | Razorpay Route / Cashfree Split / UPI Intent | Order created server-side (`payments.status = 'pending'`); HMAC-SHA256 webhook verifies signature, allocates across oldest bills (`payment_allocations`), issues `receipt_number`, and posts balanced `journal_entries` (`Dr Bank 1010 / Cr Maintenance Receivable 1100`). |
| **Platform SaaS Subscriptions** | Razorpay Subscriptions / UPI AutoPay / NEFT | Pays `platform_invoices` into `platform_payments`; activates or renews `society_subscriptions` automatically. |
| **Refunds & Chargebacks** | Gateway Refund API + Webhook | Updates `payments.status = 'refunded'`, recalculates `bills.amount_paid` via trigger, and creates a reversal `journal_entries` voucher. |

---

## 3. Messaging & Real-Time Alerts

| Channel | Provider / Protocol | Routing & Rules |
| --- | --- | --- |
| **Real-Time Gate Push** | WebSockets (Centrifugo / API Hub) + FCM / APNs high-priority data messages | Full-screen ring alert to all active flat residents on walk-in arrival; first resident decision broadcasts cancellation to sibling devices immediately. |
| **WhatsApp Business API** | Meta Cloud API / BSP (Gupshup, Interakt) | Bill PDFs, payment receipts, visitor QR passes, and urgent notices (respecting `notification_preferences`). |
| **DLT-Registered SMS (India)** | MSG91 / Kaleyra / Airtel IQ | Mandatory for OTP login (`otp_challenges` / Redis), tenant invites, and critical fallback when push is undelivered after 30s. |
| **Transactional Email** | Amazon SES / Postmark | Monthly statements, scheduled `report_runs` links, SLA escalation digests, and platform GST invoices. |

---

## 4. Object Storage, Media & Document Retention

- **Storage:** S3 / GCS private buckets with per-society prefix (`/{society_id}/{module}/{entity_id}/...`).
- **Uploads:** Direct browser/mobile upload via short-lived (5-minute) **presigned PUT URLs** validated for MIME type and size (e.g., ≤ 10 MB for `ticket_attachments`, ≤ 5 MB for `import_jobs`).
- **Privacy & Lifecycle Rules:**
  - Visitor gate photos (`visits.visitor_photo_url`) auto-expire after **90 days** via bucket lifecycle policy (DPDP compliance).
  - Generated `report_runs` files auto-expire after **90 days** (`RA-3`).
  - Resident ID proof scans use SSE-KMS encryption and are accessible only via short-lived (60-second) signed GET URLs to authorized admin roles.

---

## 5. Gate Hardware & Smart Infrastructure (Wave 2–3)

| Hardware | Integration Pattern | Data Flow |
| --- | --- | --- |
| **ANPR Cameras (License Plate)** | Local Edge Bridge / Signed HTTPS Webhook | Camera reads plate → `normalise_registration()` checks Redis `vehicle:{society_id}:{reg}` → opens boom barrier for active resident vehicles and logs `vehicle_movements` automatically. |
| **RFID / FASTag Readers** | MQTT / Edge Gateway | Sticker/tag mapped to `vehicles.sticker_number` for touchless resident lane entry. |
| **Boom Barriers / Turnstiles** | Local Relay Controller via Guard App LAN / MQTT | Guard tablet or ANPR approval triggers relay pulse with fallback manual override. |
| **Biometric / QR Helper Terminals** | Signed Gate API | Maps helper `entry_code` or QR badge directly to `helper_attendance` (`entry_at` / `exit_at`). |

---

## 6. Accounting & External ERP Exports

- **Tally Prime Export:** Generates standard **Tally XML** vouchers directly from `journal_entries` + `journal_lines` and Chart of Accounts (`ledger_accounts`), filtered by date range and `status = 'posted'`.
- **Bank Statement Import:** Accepts CSV / MT940 / Excel statements into `bank_statements` + `bank_statement_lines` and runs automatic matching by exact UTR/cheque reference (`payments.reference`) and amount/date tolerance.

---

## Document History

| Version | Date | Author | Change |
| --- | --- | --- | --- |
| 1.0 | 14-12-2026 | Architecture & Product team | Initial integration blueprint for payment gateways, messaging, storage, hardware, and Tally export |
| 1.1 | 14-12-2026 | Architecture & Product team | Added §1a provider-agnostic Port/Adapter interfaces for swapping external providers in one file |
