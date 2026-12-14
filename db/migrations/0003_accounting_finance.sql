-- =============================================================================
-- SMART GATE — Migration 3: Accounting & Finance (module accounting_finance)
-- Design and user flows: docs/modules/accounting-finance.md
--
-- Scope of this draft: maintenance billing per flat, payments (online and offline),
-- receipts, dues and society expenses. Full double-entry bookkeeping is out of scope.
-- Depends on migration 1. Follows the apartment-table conventions in migration 1.
-- Money is numeric(12,2) in rupees. Nothing is deleted: bills are cancelled,
-- payments are refunded or marked bounced.
-- =============================================================================

BEGIN;
SET LOCAL search_path TO app;


-- -----------------------------------------------------------------------------
-- Settings for this module (one row per apartment)
-- -----------------------------------------------------------------------------
CREATE TABLE finance_settings (
    society_id          uuid PRIMARY KEY DEFAULT current_society_id() REFERENCES societies (id),
    bill_prefix         varchar(10) NOT NULL DEFAULT 'INV' CHECK (bill_prefix ~ '^[A-Z0-9]{1,10}$'),
    receipt_prefix      varchar(10) NOT NULL DEFAULT 'RCP' CHECK (receipt_prefix ~ '^[A-Z0-9]{1,10}$'),
    gstin               varchar(15) CHECK (gstin ~ '^[0-9]{2}[A-Z0-9]{13}$'),
    late_fee_type       text NOT NULL DEFAULT 'none' CHECK (late_fee_type IN ('none', 'fixed', 'percent')),
    late_fee_value      numeric(12,2) NOT NULL DEFAULT 0 CHECK (late_fee_value >= 0),
    grace_days          smallint NOT NULL DEFAULT 0 CHECK (grace_days BETWEEN 0 AND 90),
    online_payments     boolean NOT NULL DEFAULT false,     -- payment gateway configured
    updated_at          timestamptz NOT NULL DEFAULT now(),
    updated_by          uuid REFERENCES users (id),
    CHECK (late_fee_type <> 'percent' OR late_fee_value <= 100)
);


-- -----------------------------------------------------------------------------
-- Gap-free document numbers per apartment and Indian financial year (April – March),
-- e.g. INV/2026-27/00042. Shared with other modules (tickets and bookings use it too).
-- -----------------------------------------------------------------------------
CREATE TABLE number_sequences (
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    kind            varchar(20) NOT NULL CHECK (kind ~ '^[a-z_]+$'),
    fiscal_year     smallint NOT NULL CHECK (fiscal_year BETWEEN 2000 AND 2200),
    last_number     integer NOT NULL DEFAULT 0 CHECK (last_number >= 0),
    PRIMARY KEY (society_id, kind, fiscal_year)
);

CREATE FUNCTION next_document_number(p_society uuid, p_kind text, p_prefix text, p_on date DEFAULT current_date)
RETURNS text LANGUAGE plpgsql SET search_path = app AS $$
DECLARE
    v_fy smallint := CASE WHEN extract(month FROM p_on) >= 4
                          THEN extract(year FROM p_on) ELSE extract(year FROM p_on) - 1 END;
    v_n  integer;
BEGIN
    INSERT INTO number_sequences AS s (society_id, kind, fiscal_year, last_number)
    VALUES (p_society, p_kind, v_fy, 1)
    ON CONFLICT (society_id, kind, fiscal_year) DO UPDATE SET last_number = s.last_number + 1
    RETURNING s.last_number INTO v_n;
    RETURN format('%s/%s-%s/%s', p_prefix, v_fy, lpad(((v_fy + 1) % 100)::text, 2, '0'),
                  lpad(v_n::text, 5, '0'));
END;
$$;

-- Batch-allocate a contiguous block of document numbers in a single row lock (for bulk billing / Redis sequence pools)
CREATE FUNCTION allocate_document_numbers(
    p_society uuid,
    p_kind    text,
    p_prefix  text,
    p_count   integer,
    p_on      date DEFAULT current_date
) RETURNS TABLE (
    fy           smallint,
    fy_label     text,
    doc_prefix   text,
    start_number integer,
    end_number   integer
) LANGUAGE plpgsql SET search_path = app AS $$
DECLARE
    v_fy  smallint := CASE WHEN extract(month FROM p_on) >= 4
                           THEN extract(year FROM p_on) ELSE extract(year FROM p_on) - 1 END;
    v_end integer;
BEGIN
    IF p_count IS NULL OR p_count < 1 THEN
        RAISE EXCEPTION 'p_count must be >= 1';
    END IF;
    INSERT INTO number_sequences AS s (society_id, kind, fiscal_year, last_number)
    VALUES (p_society, p_kind, v_fy, p_count)
    ON CONFLICT (society_id, kind, fiscal_year) DO UPDATE SET last_number = s.last_number + p_count
    RETURNING s.last_number INTO v_end;

    RETURN QUERY SELECT
        v_fy,
        format('%s-%s', v_fy, lpad(((v_fy + 1) % 100)::text, 2, '0')),
        p_prefix,
        v_end - p_count + 1,
        v_end;
END;
$$;


-- -----------------------------------------------------------------------------
-- What a flat is charged each cycle
--   fixed           the same amount for every flat
--   per_sqft        flats.area_sqft × rate_per_sqft
--   per_flat_type   amount from charge_head_rates for the flat's type
-- -----------------------------------------------------------------------------
CREATE TABLE charge_heads (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    name            varchar(60) NOT NULL,                  -- Maintenance, Sinking fund, Water …
    description     text,
    calculation     text NOT NULL CHECK (calculation IN ('fixed', 'per_sqft', 'per_flat_type')),
    amount          numeric(12,2) CHECK (amount >= 0),
    rate_per_sqft   numeric(10,4) CHECK (rate_per_sqft >= 0),
    tax_percent     numeric(5,2) NOT NULL DEFAULT 0 CHECK (tax_percent BETWEEN 0 AND 28),
    is_active       boolean NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    updated_by      uuid REFERENCES users (id),
    UNIQUE (society_id, id),
    CHECK (calculation <> 'fixed' OR amount IS NOT NULL),
    CHECK (calculation <> 'per_sqft' OR rate_per_sqft IS NOT NULL)
);
CREATE UNIQUE INDEX charge_heads_name_uq ON charge_heads (society_id, lower(name));

CREATE TABLE charge_head_rates (
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    charge_head_id  uuid NOT NULL,
    flat_type_id    uuid NOT NULL,
    amount          numeric(12,2) NOT NULL CHECK (amount >= 0),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    updated_by      uuid REFERENCES users (id),
    PRIMARY KEY (charge_head_id, flat_type_id),
    FOREIGN KEY (society_id, charge_head_id) REFERENCES charge_heads (society_id, id),
    FOREIGN KEY (society_id, flat_type_id)   REFERENCES flat_types (society_id, id)
);


-- -----------------------------------------------------------------------------
-- Billing cycles and bills
-- -----------------------------------------------------------------------------
CREATE TABLE billing_cycles (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    name            varchar(40) NOT NULL,                  -- "November 2026"
    period_start    date NOT NULL,
    period_end      date NOT NULL,
    bill_date       date NOT NULL,
    due_date        date NOT NULL,
    status          text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'issued', 'closed')),
    issued_at       timestamptz,
    issued_by       uuid REFERENCES users (id),
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    updated_by      uuid REFERENCES users (id),
    UNIQUE (society_id, id),
    CHECK (period_end >= period_start),
    CHECK (due_date >= bill_date),
    CHECK (status = 'draft' OR (issued_at IS NOT NULL AND issued_by IS NOT NULL)),
    UNIQUE (society_id, period_start, period_end)
);

CREATE TABLE bills (
    id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id              uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    bill_number             varchar(30) NOT NULL,
    kind                    text NOT NULL DEFAULT 'regular'
                            CHECK (kind IN ('regular', 'adhoc', 'opening_balance')),
    billing_cycle_id        uuid,
    flat_id                 uuid NOT NULL,
    billing_party           text NOT NULL CHECK (billing_party IN ('owner', 'tenant')),   -- FR-14
    billed_to_resident_id   uuid,
    bill_date               date NOT NULL,
    due_date                date NOT NULL,
    subtotal                numeric(12,2) NOT NULL CHECK (subtotal >= 0),
    tax_amount              numeric(12,2) NOT NULL DEFAULT 0 CHECK (tax_amount >= 0),
    late_fee                numeric(12,2) NOT NULL DEFAULT 0 CHECK (late_fee >= 0),
    total_amount            numeric(12,2) NOT NULL,
    amount_paid             numeric(12,2) NOT NULL DEFAULT 0 CHECK (amount_paid >= 0),   -- kept by trigger
    status                  text NOT NULL DEFAULT 'draft'
                            CHECK (status IN ('draft', 'issued', 'partially_paid', 'paid', 'cancelled')),
    issued_at               timestamptz,
    cancelled_reason        text,
    created_at              timestamptz NOT NULL DEFAULT now(),
    updated_at              timestamptz NOT NULL DEFAULT now(),
    created_by              uuid REFERENCES users (id),
    updated_by              uuid REFERENCES users (id),
    FOREIGN KEY (society_id, billing_cycle_id)      REFERENCES billing_cycles (society_id, id),
    FOREIGN KEY (society_id, flat_id)               REFERENCES flats (society_id, id),
    FOREIGN KEY (society_id, billed_to_resident_id) REFERENCES residents (society_id, id),
    UNIQUE (society_id, id),
    UNIQUE (society_id, bill_number),
    CHECK (total_amount = subtotal + tax_amount + late_fee),
    CHECK (amount_paid <= total_amount),
    CHECK ((kind = 'regular') = (billing_cycle_id IS NOT NULL)),
    CHECK (due_date >= bill_date),
    CHECK (status <> 'cancelled' OR cancelled_reason IS NOT NULL),
    CHECK (status = 'draft' OR status = 'cancelled' OR issued_at IS NOT NULL)
);
-- One live regular bill per flat per cycle
CREATE UNIQUE INDEX bills_cycle_flat_uq ON bills (billing_cycle_id, flat_id)
    WHERE kind = 'regular' AND status <> 'cancelled';
CREATE INDEX bills_flat_idx ON bills (flat_id, bill_date DESC);
CREATE INDEX bills_open_idx ON bills (society_id, due_date) WHERE status IN ('issued', 'partially_paid');

CREATE TABLE bill_lines (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    bill_id         uuid NOT NULL,
    charge_head_id  uuid,                                    -- NULL for a one-off line
    description     varchar(200) NOT NULL,
    quantity        numeric(10,2) NOT NULL DEFAULT 1 CHECK (quantity > 0),   -- sq ft for per_sqft
    rate            numeric(12,4) NOT NULL CHECK (rate >= 0),
    amount          numeric(12,2) NOT NULL CHECK (amount >= 0),
    tax_percent     numeric(5,2) NOT NULL DEFAULT 0 CHECK (tax_percent BETWEEN 0 AND 28),
    tax_amount      numeric(12,2) NOT NULL DEFAULT 0 CHECK (tax_amount >= 0),
    created_at      timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY (society_id, bill_id)        REFERENCES bills (society_id, id),
    FOREIGN KEY (society_id, charge_head_id) REFERENCES charge_heads (society_id, id)
);
CREATE INDEX bill_lines_bill_idx ON bill_lines (bill_id);


-- -----------------------------------------------------------------------------
-- Payments and how they are applied to bills
-- -----------------------------------------------------------------------------
CREATE TABLE payments (
    id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id              uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    receipt_number          varchar(30),                  -- given when the payment succeeds
    flat_id                 uuid NOT NULL,
    paid_by_resident_id     uuid,
    amount                  numeric(12,2) NOT NULL CHECK (amount > 0),
    channel                 text NOT NULL CHECK (channel IN ('online', 'offline')),
    method                  text NOT NULL CHECK (method IN
                                ('upi', 'card', 'netbanking', 'cash', 'cheque', 'bank_transfer')),
    reference               varchar(100),                 -- cheque number, UTR
    gateway_order_id        varchar(100),
    gateway_payment_id      varchar(100),
    status                  text NOT NULL DEFAULT 'pending'
                            CHECK (status IN ('pending', 'succeeded', 'failed', 'refunded', 'bounced')),
    paid_at                 timestamptz,
    failure_reason          text,
    refunded_at             timestamptz,
    recorded_by             uuid REFERENCES users (id),   -- staff, for offline payments
    created_at              timestamptz NOT NULL DEFAULT now(),
    updated_at              timestamptz NOT NULL DEFAULT now(),
    created_by              uuid REFERENCES users (id),
    updated_by              uuid REFERENCES users (id),
    FOREIGN KEY (society_id, flat_id)             REFERENCES flats (society_id, id),
    FOREIGN KEY (society_id, paid_by_resident_id) REFERENCES residents (society_id, id),
    UNIQUE (society_id, id),
    UNIQUE (society_id, receipt_number),
    CHECK (channel <> 'online' OR gateway_order_id IS NOT NULL),
    CHECK (channel <> 'offline' OR recorded_by IS NOT NULL),
    CHECK (method <> 'cheque' OR reference IS NOT NULL),
    CHECK (status <> 'succeeded' OR (paid_at IS NOT NULL AND receipt_number IS NOT NULL)),
    CHECK (status <> 'refunded' OR refunded_at IS NOT NULL),
    CHECK (status NOT IN ('failed', 'bounced') OR failure_reason IS NOT NULL)
);
CREATE UNIQUE INDEX payments_gateway_uq ON payments (society_id, gateway_payment_id) WHERE gateway_payment_id IS NOT NULL;
CREATE INDEX payments_flat_idx    ON payments (flat_id, created_at DESC);
CREATE INDEX payments_pending_idx ON payments (society_id, created_at) WHERE status = 'pending';

CREATE TABLE payment_allocations (
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    payment_id      uuid NOT NULL,
    bill_id         uuid NOT NULL,
    amount          numeric(12,2) NOT NULL CHECK (amount > 0),
    created_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    PRIMARY KEY (payment_id, bill_id),
    FOREIGN KEY (society_id, payment_id) REFERENCES payments (society_id, id),
    FOREIGN KEY (society_id, bill_id)    REFERENCES bills (society_id, id)
);
CREATE INDEX payment_allocations_bill_idx ON payment_allocations (bill_id);

-- Recalculate what has been paid on a bill from its succeeded payments
CREATE FUNCTION recompute_bill_payment(p_bill_id uuid) RETURNS void
LANGUAGE sql SET search_path = app AS $$
    UPDATE bills b
       SET amount_paid = x.paid,
           status = CASE
                        WHEN b.status IN ('draft', 'cancelled') THEN b.status
                        WHEN x.paid >= b.total_amount THEN 'paid'
                        WHEN x.paid > 0 THEN 'partially_paid'
                        ELSE 'issued'
                    END
      FROM (SELECT coalesce(sum(a.amount), 0) AS paid
              FROM payment_allocations a
              JOIN payments p ON p.id = a.payment_id AND p.status = 'succeeded'
             WHERE a.bill_id = p_bill_id) x
     WHERE b.id = p_bill_id;
$$;

-- Allocations: only to issued bills of the same flat, never more than the payment or the bill
CREATE FUNCTION payment_allocations_check() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
DECLARE
    v_pay   payments%ROWTYPE;
    v_bill  bills%ROWTYPE;
BEGIN
    SELECT * INTO v_pay  FROM payments WHERE id = NEW.payment_id FOR UPDATE;
    SELECT * INTO v_bill FROM bills    WHERE id = NEW.bill_id    FOR UPDATE;
    IF v_pay.flat_id <> v_bill.flat_id THEN
        RAISE EXCEPTION 'payment and bill belong to different flats';
    END IF;
    IF v_bill.status NOT IN ('issued', 'partially_paid') THEN
        RAISE EXCEPTION 'bill % is %, so it cannot take payments', v_bill.bill_number, v_bill.status;
    END IF;
    IF (SELECT coalesce(sum(amount), 0) FROM payment_allocations
         WHERE payment_id = NEW.payment_id AND bill_id <> NEW.bill_id) + NEW.amount > v_pay.amount THEN
        RAISE EXCEPTION 'allocations exceed the payment amount';
    END IF;
    IF (SELECT coalesce(sum(a.amount), 0) FROM payment_allocations a
          JOIN payments p ON p.id = a.payment_id AND p.status IN ('pending', 'succeeded')
         WHERE a.bill_id = NEW.bill_id AND a.payment_id <> NEW.payment_id) + NEW.amount > v_bill.total_amount THEN
        RAISE EXCEPTION 'allocations exceed the bill total';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER payment_allocations_check
    BEFORE INSERT OR UPDATE ON payment_allocations
    FOR EACH ROW EXECUTE FUNCTION payment_allocations_check();

CREATE FUNCTION payment_allocations_after() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
BEGIN
    PERFORM recompute_bill_payment(NEW.bill_id);
    RETURN NULL;
END;
$$;
CREATE TRIGGER payment_allocations_after
    AFTER INSERT OR UPDATE ON payment_allocations
    FOR EACH ROW EXECUTE FUNCTION payment_allocations_after();

-- A payment succeeding, failing, bouncing or being refunded changes its bills
CREATE FUNCTION payments_status_after() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
DECLARE
    v_bill uuid;
BEGIN
    FOR v_bill IN SELECT bill_id FROM payment_allocations WHERE payment_id = NEW.id LOOP
        PERFORM recompute_bill_payment(v_bill);
    END LOOP;
    RETURN NULL;
END;
$$;
CREATE TRIGGER payments_status_after
    AFTER UPDATE OF status ON payments
    FOR EACH ROW WHEN (OLD.status IS DISTINCT FROM NEW.status)
    EXECUTE FUNCTION payments_status_after();


-- -----------------------------------------------------------------------------
-- Society expenses (paid out by the society)
-- -----------------------------------------------------------------------------
CREATE TABLE expenses (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id          uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    category            varchar(60) NOT NULL,          -- Security agency, Electricity, Repairs …
    vendor_name         varchar(100),
    description         text,
    amount              numeric(12,2) NOT NULL CHECK (amount > 0),
    expense_date        date NOT NULL,
    payment_method      text CHECK (payment_method IN ('upi', 'card', 'netbanking', 'cash', 'cheque', 'bank_transfer')),
    reference           varchar(100),
    attachment_url      text,                          -- invoice or receipt scan
    status              text NOT NULL DEFAULT 'submitted'
                        CHECK (status IN ('submitted', 'approved', 'rejected', 'paid')),
    approved_by         uuid REFERENCES users (id),
    approved_at         timestamptz,
    rejection_reason    text,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    created_by          uuid REFERENCES users (id),
    updated_by          uuid REFERENCES users (id),
    UNIQUE (society_id, id),
    CHECK (status NOT IN ('approved', 'paid') OR (approved_by IS NOT NULL AND approved_at IS NOT NULL)),
    CHECK (status <> 'rejected' OR rejection_reason IS NOT NULL),
    CHECK (approved_by IS NULL OR approved_by IS DISTINCT FROM created_by)   -- no self-approval
);
CREATE INDEX expenses_date_idx ON expenses (society_id, expense_date DESC);
CREATE INDEX expenses_open_idx ON expenses (society_id, created_at) WHERE status = 'submitted';


-- -----------------------------------------------------------------------------
-- Views
-- -----------------------------------------------------------------------------

-- What each flat owes (issued and part-paid bills)
CREATE VIEW v_flat_dues WITH (security_invoker = true) AS
SELECT f.id AS flat_id, b2.name AS block_name, f.flat_number,
       coalesce(sum(b.total_amount), 0)                 AS billed,
       coalesce(sum(b.amount_paid), 0)                  AS paid,
       coalesce(sum(b.total_amount - b.amount_paid), 0) AS outstanding,
       min(b.due_date) FILTER (WHERE b.status IN ('issued', 'partially_paid')) AS oldest_due_date
  FROM flats f
  JOIN blocks b2 ON b2.id = f.block_id
  LEFT JOIN bills b ON b.flat_id = f.id AND b.status IN ('issued', 'partially_paid', 'paid')
 WHERE f.is_active
 GROUP BY f.id, b2.name, f.flat_number;

-- Collection per billing cycle
CREATE VIEW v_cycle_collection WITH (security_invoker = true) AS
SELECT c.id AS billing_cycle_id, c.name, c.due_date,
       count(b.id)                          AS bills,
       coalesce(sum(b.total_amount), 0)     AS billed,
       coalesce(sum(b.amount_paid), 0)      AS collected,
       count(b.id) FILTER (WHERE b.status = 'paid') AS bills_paid
  FROM billing_cycles c
  LEFT JOIN bills b ON b.billing_cycle_id = c.id AND b.status <> 'cancelled'
 GROUP BY c.id, c.name, c.due_date;


-- -----------------------------------------------------------------------------
-- New apartments get their finance settings row
-- -----------------------------------------------------------------------------
CREATE FUNCTION init_society_accounting_finance(p_society uuid) RETURNS void
LANGUAGE sql SET search_path = app AS $$
    INSERT INTO finance_settings (society_id) VALUES (p_society);
$$;
REVOKE ALL ON FUNCTION init_society_accounting_finance(uuid) FROM PUBLIC;

CREATE TRIGGER societies_init_03_accounting_finance
    AFTER INSERT ON societies
    FOR EACH ROW EXECUTE FUNCTION society_init_trigger('init_society_accounting_finance');

SELECT init_society_accounting_finance(id) FROM societies;   -- apartments that already exist


-- -----------------------------------------------------------------------------
-- updated_at triggers and isolation
-- -----------------------------------------------------------------------------
DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY[
        'finance_settings', 'charge_heads', 'charge_head_rates', 'billing_cycles',
        'bills', 'payments', 'expenses'
    ] LOOP
        EXECUTE format(
            'CREATE TRIGGER %I BEFORE UPDATE ON app.%I
                 FOR EACH ROW EXECUTE FUNCTION app.set_updated_at()',
            t || '_updated_at', t);
    END LOOP;
END;
$$;

SELECT enable_society_isolation(t::regclass)
  FROM unnest(ARRAY[
        'finance_settings', 'number_sequences', 'charge_heads', 'charge_head_rates',
        'billing_cycles', 'bills', 'bill_lines', 'payments', 'payment_allocations', 'expenses'
       ]) AS t;

SELECT check_society_isolation();
INSERT INTO schema_migrations (version, name) VALUES (3, 'accounting_finance');

COMMIT;
