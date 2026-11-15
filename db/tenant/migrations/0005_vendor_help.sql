-- =============================================================================
-- SMART GATE — Tenant migration 5: Vendor & Domestic Help (module vendor_help)
-- Design: docs/modules/vendor-help.md
--
-- Daily help (maids, cooks, drivers …) who work for one or more flats and enter
-- through the gate every day, and the society's service vendors and contracts.
-- Run with search_path set to the apartment schema. Uses gates from migration 2.
-- =============================================================================

DO $$
BEGIN
    IF current_schema() IS NULL OR current_schema() !~ '^apt_[a-z0-9_]{3,40}$' THEN
        RAISE EXCEPTION 'search_path must start with the apartment schema (apt_...); current schema is %',
            coalesce(current_schema(), '(none)');
    END IF;
END;
$$;


-- -----------------------------------------------------------------------------
-- Daily help
-- -----------------------------------------------------------------------------
CREATE TABLE helpers (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    full_name           varchar(100) NOT NULL CHECK (char_length(btrim(full_name)) BETWEEN 2 AND 100),
    mobile              varchar(10) CHECK (mobile ~ '^[0-9]{10}$'),
    photo_url           text,
    helper_type         text NOT NULL CHECK (helper_type IN
                            ('maid', 'cook', 'driver', 'nanny', 'cleaner', 'gardener', 'caretaker', 'other')),
    id_proof_type       text CHECK (id_proof_type IN
                            ('aadhaar', 'pan', 'passport', 'driving_licence', 'voter_id', 'other')),
    id_proof_number     text,        -- encrypt in the application; Aadhaar: last 4 digits only
    id_proof_url        text,
    police_verified     boolean NOT NULL DEFAULT false,
    verified_on         date,
    verified_by         uuid REFERENCES platform.users (id),
    entry_code          char(6) NOT NULL CHECK (entry_code ~ '^[0-9]{6}$'),   -- typed or scanned at the gate
    status              text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'inactive', 'blocked')),
    blocked_reason      text,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    created_by          uuid REFERENCES platform.users (id),
    updated_by          uuid REFERENCES platform.users (id),
    CHECK (NOT police_verified OR (verified_on IS NOT NULL AND verified_by IS NOT NULL)),
    CHECK (status <> 'blocked' OR blocked_reason IS NOT NULL),
    CHECK (id_proof_number IS NULL OR id_proof_type IS NOT NULL)
);
CREATE UNIQUE INDEX helpers_entry_code_uq ON helpers (entry_code) WHERE status = 'active';
CREATE UNIQUE INDEX helpers_mobile_uq     ON helpers (mobile) WHERE mobile IS NOT NULL AND status <> 'inactive';
CREATE INDEX helpers_name_idx ON helpers (lower(full_name) text_pattern_ops);

-- Which flats a helper works for, and when
CREATE TABLE helper_flats (
    id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    helper_id               uuid NOT NULL REFERENCES helpers (id),
    flat_id                 uuid NOT NULL REFERENCES flats (id),
    added_by_resident_id    uuid REFERENCES residents (id),
    work_days               smallint[] NOT NULL DEFAULT '{1,2,3,4,5,6,7}'      -- 1 = Monday … 7 = Sunday
                            CHECK (work_days <@ '{1,2,3,4,5,6,7}'::smallint[] AND cardinality(work_days) >= 1),
    start_time              time,
    end_time                time,
    start_date              date NOT NULL DEFAULT current_date,
    end_date                date,
    status                  text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'ended')),
    created_at              timestamptz NOT NULL DEFAULT now(),
    updated_at              timestamptz NOT NULL DEFAULT now(),
    created_by              uuid REFERENCES platform.users (id),
    updated_by              uuid REFERENCES platform.users (id),
    CHECK (end_time IS NULL OR start_time IS NULL OR end_time > start_time),
    CHECK (end_date IS NULL OR end_date >= start_date),
    CHECK (status <> 'ended' OR end_date IS NOT NULL)
);
CREATE UNIQUE INDEX helper_flats_open_uq ON helper_flats (helper_id, flat_id) WHERE status = 'active';
CREATE INDEX helper_flats_flat_idx ON helper_flats (flat_id) WHERE status = 'active';

-- Entry and exit at the gate
CREATE TABLE helper_attendance (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    helper_id           uuid NOT NULL REFERENCES helpers (id),
    gate_id             uuid REFERENCES gates (id),
    entry_at            timestamptz NOT NULL DEFAULT now(),
    exit_at             timestamptz,
    entry_recorded_by   uuid NOT NULL REFERENCES platform.users (id),
    exit_recorded_by    uuid REFERENCES platform.users (id),
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    CHECK (exit_at IS NULL OR exit_at >= entry_at),
    CHECK ((exit_at IS NULL) = (exit_recorded_by IS NULL))
);
-- A helper can be inside only once at a time
CREATE UNIQUE INDEX helper_attendance_inside_uq ON helper_attendance (helper_id) WHERE exit_at IS NULL;
CREATE INDEX helper_attendance_day_idx ON helper_attendance (helper_id, entry_at DESC);

-- Only active, unblocked helpers may enter
CREATE FUNCTION helper_attendance_check() RETURNS trigger
LANGUAGE plpgsql SET search_path FROM CURRENT AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM helpers h WHERE h.id = NEW.helper_id AND h.status = 'active') THEN
        RAISE EXCEPTION 'helper is not active (inactive or blocked) and cannot enter';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER helper_attendance_check
    BEFORE INSERT ON helper_attendance
    FOR EACH ROW EXECUTE FUNCTION helper_attendance_check();

-- Residents' ratings of their help (one per resident per helper)
CREATE TABLE helper_reviews (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    helper_id       uuid NOT NULL REFERENCES helpers (id),
    resident_id     uuid NOT NULL REFERENCES residents (id),
    rating          smallint NOT NULL CHECK (rating BETWEEN 1 AND 5),
    comment         text,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    UNIQUE (helper_id, resident_id)
);


-- -----------------------------------------------------------------------------
-- Society vendors and contracts (security agency, lift AMC, pest control …)
-- -----------------------------------------------------------------------------
CREATE TABLE vendors (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name            varchar(150) NOT NULL,
    service_type    varchar(60) NOT NULL,           -- Security, Lift AMC, Housekeeping, Plumbing …
    contact_name    varchar(100),
    mobile          varchar(10) CHECK (mobile ~ '^[0-9]{10}$'),
    email           extensions.citext,
    gstin           varchar(15) CHECK (gstin ~ '^[0-9]{2}[A-Z0-9]{13}$'),
    address         text,
    is_active       boolean NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES platform.users (id),
    updated_by      uuid REFERENCES platform.users (id)
);
CREATE UNIQUE INDEX vendors_name_uq ON vendors (lower(name), lower(service_type));

CREATE TABLE vendor_contracts (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    vendor_id       uuid NOT NULL REFERENCES vendors (id),
    title           varchar(150) NOT NULL,
    start_date      date NOT NULL,
    end_date        date NOT NULL,
    amount          numeric(12,2) CHECK (amount >= 0),
    billing_frequency text CHECK (billing_frequency IN ('monthly', 'quarterly', 'half_yearly', 'yearly', 'one_time')),
    document_url    text,
    renewal_reminder_days smallint NOT NULL DEFAULT 30 CHECK (renewal_reminder_days BETWEEN 0 AND 180),
    status          text NOT NULL DEFAULT 'active' CHECK (status IN ('draft', 'active', 'expired', 'terminated')),
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES platform.users (id),
    updated_by      uuid REFERENCES platform.users (id),
    CHECK (end_date >= start_date)
);
CREATE INDEX vendor_contracts_end_idx ON vendor_contracts (end_date) WHERE status = 'active';


-- -----------------------------------------------------------------------------
-- Views
-- -----------------------------------------------------------------------------
CREATE VIEW v_helpers_inside AS
SELECT a.id AS attendance_id, h.id AS helper_id, h.full_name, h.helper_type, h.photo_url, a.entry_at
  FROM helper_attendance a
  JOIN helpers h ON h.id = a.helper_id
 WHERE a.exit_at IS NULL;


DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['helpers', 'helper_flats', 'helper_attendance', 'helper_reviews',
                             'vendors', 'vendor_contracts'] LOOP
        EXECUTE format(
            'CREATE TRIGGER %I BEFORE UPDATE ON %I.%I
                 FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at()',
            t || '_updated_at', current_schema(), t);
    END LOOP;
END;
$$;
