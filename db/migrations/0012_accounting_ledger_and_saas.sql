-- =============================================================================
-- SMART GATE — Migration 12: Double-Entry Accounting, Bank Reconciliation & SaaS Billing
-- Design: docs/modules/accounting-finance.md, docs/PRODUCT_STRATEGY.md
--
-- Adds:
--   Part A (Apartment tables, RLS isolated):
--     - ledger_accounts, journal_entries, journal_lines (balanced double-entry)
--     - bank_statements, bank_statement_lines (bank/UPI UTR reconciliation)
--     - v_trial_balance, v_income_expense, v_balance_sheet
--     - init_society_ledger() default Chart of Accounts per society
--   Part B (Platform tables):
--     - plans pricing/trial/module extensions
--     - society_subscriptions, platform_invoices, platform_payments
-- =============================================================================

BEGIN;
SET LOCAL search_path TO app;


-- =============================================================================
-- PART A: Double-Entry Bookkeeping & Bank Reconciliation (Module 5)
-- =============================================================================

CREATE TABLE ledger_accounts (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id          uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    code                varchar(20) NOT NULL CHECK (code ~ '^[0-9A-Z-]{2,20}$'),
    name                varchar(100) NOT NULL CHECK (char_length(btrim(name)) BETWEEN 2 AND 100),
    account_type        text NOT NULL CHECK (account_type IN ('asset', 'liability', 'equity', 'income', 'expense')),
    parent_account_id   uuid,
    is_system           boolean NOT NULL DEFAULT false,
    opening_balance     numeric(14,2) NOT NULL DEFAULT 0,
    is_active           boolean NOT NULL DEFAULT true,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    created_by          uuid REFERENCES users (id),
    updated_by          uuid REFERENCES users (id),
    UNIQUE (society_id, id),
    FOREIGN KEY (society_id, parent_account_id) REFERENCES ledger_accounts (society_id, id)
);
CREATE UNIQUE INDEX ledger_accounts_code_uq ON ledger_accounts (society_id, lower(code));
CREATE UNIQUE INDEX ledger_accounts_name_uq ON ledger_accounts (society_id, lower(name));

CREATE TABLE journal_entries (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id          uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    voucher_number      varchar(40) NOT NULL,
    entry_date          date NOT NULL,
    source_type         text NOT NULL CHECK (source_type IN
                            ('bill', 'payment', 'expense', 'late_fee', 'opening', 'manual', 'reversal')),
    source_id           uuid,
    narration           text NOT NULL CHECK (char_length(btrim(narration)) >= 2),
    status              text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'posted', 'reversed')),
    reversed_entry_id   uuid,
    posted_at           timestamptz,
    posted_by           uuid REFERENCES users (id),
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    created_by          uuid REFERENCES users (id),
    updated_by          uuid REFERENCES users (id),
    UNIQUE (society_id, id),
    FOREIGN KEY (society_id, reversed_entry_id) REFERENCES journal_entries (society_id, id),
    CHECK (status <> 'posted' OR (posted_at IS NOT NULL AND posted_by IS NOT NULL))
);
CREATE UNIQUE INDEX journal_entries_voucher_uq ON journal_entries (society_id, voucher_number);
CREATE INDEX journal_entries_date_idx ON journal_entries (society_id, entry_date DESC);
CREATE INDEX journal_entries_source_idx ON journal_entries (society_id, source_type, source_id)
    WHERE source_id IS NOT NULL;

CREATE TABLE journal_lines (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id          uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    journal_entry_id    uuid NOT NULL,
    account_id          uuid NOT NULL,
    debit               numeric(14,2) NOT NULL DEFAULT 0 CHECK (debit >= 0),
    credit              numeric(14,2) NOT NULL DEFAULT 0 CHECK (credit >= 0),
    line_memo           varchar(200),
    created_at          timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY (society_id, journal_entry_id) REFERENCES journal_entries (society_id, id),
    FOREIGN KEY (society_id, account_id)       REFERENCES ledger_accounts (society_id, id),
    CHECK ((debit > 0 AND credit = 0) OR (credit > 0 AND debit = 0))
);
CREATE INDEX journal_lines_entry_idx   ON journal_lines (journal_entry_id);
CREATE INDEX journal_lines_account_idx ON journal_lines (society_id, account_id);

-- Enforce double-entry balance before posting and lock posted/reversed entries from line tampering
CREATE FUNCTION journal_entry_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
DECLARE
    v_debit  numeric(14,2);
    v_credit numeric(14,2);
    v_cnt    integer;
BEGIN
    IF NEW.status = 'posted' AND (TG_OP = 'INSERT' OR OLD.status IS DISTINCT FROM 'posted') THEN
        SELECT coalesce(sum(jl.debit), 0), coalesce(sum(jl.credit), 0), count(*)
          INTO v_debit, v_credit, v_cnt
          FROM journal_lines jl
         WHERE jl.journal_entry_id = NEW.id;

        IF v_cnt < 2 OR v_debit <= 0 OR v_debit <> v_credit THEN
            RAISE EXCEPTION 'journal entry % cannot be posted: lines=%, debit=%, credit=% (must be balanced and non-zero)',
                NEW.voucher_number, v_cnt, v_debit, v_credit;
        END IF;
        IF NEW.posted_at IS NULL THEN
            NEW.posted_at := now();
        END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER journal_entries_guard
    BEFORE INSERT OR UPDATE OF status ON journal_entries
    FOR EACH ROW EXECUTE FUNCTION journal_entry_guard();

CREATE FUNCTION journal_lines_immutable_after_post() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
DECLARE
    v_status text;
BEGIN
    SELECT je.status INTO v_status
      FROM journal_entries je
     WHERE je.id = coalesce(NEW.journal_entry_id, OLD.journal_entry_id);

    IF v_status IN ('posted', 'reversed') THEN
        RAISE EXCEPTION 'cannot modify lines of a % journal entry (create a reversal instead)', v_status;
    END IF;
    RETURN coalesce(NEW, OLD);
END;
$$;
CREATE TRIGGER journal_lines_immutable
    BEFORE INSERT OR UPDATE OR DELETE ON journal_lines
    FOR EACH ROW EXECUTE FUNCTION journal_lines_immutable_after_post();


-- Bank statement imports & reconciliation
CREATE TABLE bank_statements (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id          uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    account_id          uuid NOT NULL,
    period_start        date NOT NULL,
    period_end          date NOT NULL,
    opening_balance     numeric(14,2) NOT NULL DEFAULT 0,
    closing_balance     numeric(14,2) NOT NULL DEFAULT 0,
    file_url            text,
    status              text NOT NULL DEFAULT 'uploaded'
                        CHECK (status IN ('uploaded', 'reconciling', 'reconciled')),
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    created_by          uuid REFERENCES users (id),
    UNIQUE (society_id, id),
    FOREIGN KEY (society_id, account_id) REFERENCES ledger_accounts (society_id, id),
    CHECK (period_end >= period_start)
);

CREATE TABLE bank_statement_lines (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id          uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    statement_id        uuid NOT NULL,
    txn_date            date NOT NULL,
    utr_reference       varchar(100),
    description         text NOT NULL,
    amount              numeric(14,2) NOT NULL CHECK (amount > 0),
    direction           text NOT NULL CHECK (direction IN ('credit', 'debit')),
    match_status        text NOT NULL DEFAULT 'unmatched'
                        CHECK (match_status IN ('unmatched', 'matched', 'ignored')),
    matched_payment_id  uuid,
    matched_expense_id  uuid,
    matched_by          uuid REFERENCES users (id),
    matched_at          timestamptz,
    created_at          timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY (society_id, statement_id)       REFERENCES bank_statements (society_id, id),
    FOREIGN KEY (society_id, matched_payment_id) REFERENCES payments (society_id, id),
    FOREIGN KEY (society_id, matched_expense_id) REFERENCES expenses (society_id, id),
    CHECK (matched_payment_id IS NULL OR matched_expense_id IS NULL),
    CHECK (match_status <> 'matched' OR (matched_payment_id IS NOT NULL OR matched_expense_id IS NOT NULL))
);
CREATE INDEX bank_lines_unmatched_idx ON bank_statement_lines (society_id, statement_id, txn_date)
    WHERE match_status = 'unmatched';
CREATE INDEX bank_lines_utr_idx ON bank_statement_lines (society_id, utr_reference)
    WHERE utr_reference IS NOT NULL;


-- Financial statement views (security_invoker = true)
CREATE VIEW v_trial_balance WITH (security_invoker = true) AS
SELECT a.id AS account_id, a.code AS account_code, a.name AS account_name, a.account_type,
       a.opening_balance,
       coalesce(sum(jl.debit), 0)::numeric(14,2)  AS total_debit,
       coalesce(sum(jl.credit), 0)::numeric(14,2) AS total_credit,
       (a.opening_balance + coalesce(sum(jl.debit), 0) - coalesce(sum(jl.credit), 0))::numeric(14,2) AS net_balance
  FROM ledger_accounts a
  LEFT JOIN journal_lines jl ON jl.account_id = a.id
  LEFT JOIN journal_entries je ON je.id = jl.journal_entry_id AND je.status = 'posted'
 WHERE a.is_active
 GROUP BY a.id, a.code, a.name, a.account_type, a.opening_balance;

CREATE VIEW v_income_expense WITH (security_invoker = true) AS
SELECT account_id, account_code, account_name, account_type,
       CASE WHEN account_type = 'income' THEN (total_credit - total_debit)
            ELSE (total_debit - total_credit) END AS amount
  FROM v_trial_balance
 WHERE account_type IN ('income', 'expense');

CREATE VIEW v_balance_sheet WITH (security_invoker = true) AS
SELECT account_id, account_code, account_name, account_type,
       CASE WHEN account_type = 'asset' THEN net_balance
            ELSE -net_balance END AS balance
  FROM v_trial_balance
 WHERE account_type IN ('asset', 'liability', 'equity');


-- Seed standard society Chart of Accounts on new society creation
CREATE FUNCTION init_society_ledger(p_society uuid) RETURNS void
LANGUAGE sql SET search_path = app AS $$
    INSERT INTO ledger_accounts (society_id, code, name, account_type, is_system) VALUES
        (p_society, '1000', 'Cash in Hand',                  'asset',     true),
        (p_society, '1010', 'Society Bank Account',          'asset',     true),
        (p_society, '1100', 'Maintenance Receivable',        'asset',     true),
        (p_society, '2010', 'Security Deposits Payable',     'liability', true),
        (p_society, '2020', 'Vendor Accounts Payable',       'liability', true),
        (p_society, '2030', 'GST Output Payable',            'liability', true),
        (p_society, '3000', 'Sinking & Corpus Fund',         'equity',    true),
        (p_society, '4000', 'Maintenance Charges Income',    'income',    true),
        (p_society, '4010', 'Late Fee & Penalty Income',     'income',    true),
        (p_society, '4020', 'Amenity & Parking Income',      'income',    true),
        (p_society, '5000', 'Security & Housekeeping Cost',  'expense',   true),
        (p_society, '5010', 'Common Utility & Power Cost',   'expense',   true),
        (p_society, '5020', 'Repairs, AMC & Facility Cost',  'expense',   true)
    ON CONFLICT (society_id, lower(code)) DO NOTHING;
$$;
REVOKE ALL ON FUNCTION init_society_ledger(uuid) FROM PUBLIC;

CREATE TRIGGER societies_init_12_ledger
    AFTER INSERT ON societies
    FOR EACH ROW EXECUTE FUNCTION society_init_trigger('init_society_ledger');

SELECT init_society_ledger(id) FROM societies;


-- =============================================================================
-- PART B: Platform SaaS Monetization & Subscription Billing (Module 1)
-- =============================================================================

ALTER TABLE plans
    ADD COLUMN IF NOT EXISTS monthly_price     numeric(12,2) NOT NULL DEFAULT 0 CHECK (monthly_price >= 0),
    ADD COLUMN IF NOT EXISTS annual_price      numeric(12,2) NOT NULL DEFAULT 0 CHECK (annual_price >= 0),
    ADD COLUMN IF NOT EXISTS per_flat_price    numeric(8,2)  NOT NULL DEFAULT 0 CHECK (per_flat_price >= 0),
    ADD COLUMN IF NOT EXISTS trial_days        smallint      NOT NULL DEFAULT 14 CHECK (trial_days >= 0),
    ADD COLUMN IF NOT EXISTS included_modules  text[]        NOT NULL DEFAULT ARRAY['resident_flat']::text[];

CREATE TABLE society_subscriptions (
    id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id            uuid NOT NULL REFERENCES societies (id),
    plan_id               uuid NOT NULL REFERENCES plans (id),
    billing_cycle         text NOT NULL CHECK (billing_cycle IN ('monthly', 'annual')),
    status                text NOT NULL CHECK (status IN ('trialing', 'active', 'past_due', 'suspended', 'cancelled')),
    trial_ends_at         timestamptz,
    current_period_start  date NOT NULL,
    current_period_end    date NOT NULL,
    auto_renew            boolean NOT NULL DEFAULT true,
    flat_limit_override   integer CHECK (flat_limit_override > 0),
    cancelled_at          timestamptz,
    created_at            timestamptz NOT NULL DEFAULT now(),
    updated_at            timestamptz NOT NULL DEFAULT now(),
    CHECK (current_period_end >= current_period_start)
);
CREATE UNIQUE INDEX society_subscriptions_live_uq ON society_subscriptions (society_id)
    WHERE status IN ('trialing', 'active', 'past_due');

CREATE TABLE platform_invoices (
    id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    invoice_number    varchar(40) NOT NULL UNIQUE,
    society_id        uuid NOT NULL REFERENCES societies (id),
    subscription_id   uuid NOT NULL REFERENCES society_subscriptions (id),
    period_start      date NOT NULL,
    period_end        date NOT NULL,
    flat_count        integer NOT NULL DEFAULT 0 CHECK (flat_count >= 0),
    subtotal          numeric(12,2) NOT NULL CHECK (subtotal >= 0),
    tax_percent       numeric(5,2) NOT NULL DEFAULT 18.00 CHECK (tax_percent BETWEEN 0 AND 28),
    tax_amount        numeric(12,2) NOT NULL CHECK (tax_amount >= 0),
    total_amount      numeric(12,2) NOT NULL CHECK (total_amount >= 0),
    due_date          date NOT NULL,
    status            text NOT NULL DEFAULT 'issued'
                      CHECK (status IN ('draft', 'issued', 'paid', 'overdue', 'void')),
    paid_at           timestamptz,
    created_at        timestamptz NOT NULL DEFAULT now(),
    updated_at        timestamptz NOT NULL DEFAULT now(),
    CHECK (total_amount = subtotal + tax_amount)
);
CREATE INDEX platform_invoices_society_idx ON platform_invoices (society_id, due_date DESC);

CREATE TABLE platform_payments (
    id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    platform_invoice_id   uuid NOT NULL REFERENCES platform_invoices (id),
    society_id            uuid NOT NULL REFERENCES societies (id),
    amount                numeric(12,2) NOT NULL CHECK (amount > 0),
    gateway               text NOT NULL,
    gateway_order_id      varchar(100) UNIQUE,
    gateway_payment_id    varchar(100) UNIQUE,
    status                text NOT NULL CHECK (status IN ('pending', 'succeeded', 'failed', 'refunded')),
    paid_at               timestamptz,
    created_at            timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX platform_payments_invoice_idx ON platform_payments (platform_invoice_id);


-- =============================================================================
-- updated_at triggers and isolation
-- =============================================================================
DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY[
        'ledger_accounts', 'journal_entries', 'bank_statements',
        'society_subscriptions', 'platform_invoices'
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
        'ledger_accounts', 'journal_entries', 'journal_lines',
        'bank_statements', 'bank_statement_lines'
       ]) AS t;

SELECT check_society_isolation();
INSERT INTO schema_migrations (version, name) VALUES (12, 'accounting_ledger_and_saas');

COMMIT;
