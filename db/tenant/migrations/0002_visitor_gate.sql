-- =============================================================================
-- SMART GATE — Tenant migration 2: Visitor & Gate Management (module visitor_gate)
-- Design and user flows: docs/modules/visitor-gate.md
--
-- Run with search_path set to the apartment schema (provisioning and the migration
-- runner both do this). Depends on migration 1 (flats, residents).
-- Daily help and regular vendors belong to the Vendor & Domestic Help module.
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
-- Gates of the apartment (main gate, service gate …)
-- -----------------------------------------------------------------------------
CREATE TABLE gates (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name            varchar(50) NOT NULL,
    is_active       boolean NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES platform.users (id),
    updated_by      uuid REFERENCES platform.users (id)
);
CREATE UNIQUE INDEX gates_name_uq ON gates (lower(name));
INSERT INTO gates (name) VALUES ('Main gate');


-- -----------------------------------------------------------------------------
-- Pre-approved guest passes, created by residents in the app.
-- The guard types the 6-digit code or scans its QR code at the gate.
-- -----------------------------------------------------------------------------
CREATE TABLE visitor_passes (
    id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    flat_id                 uuid NOT NULL REFERENCES flats (id),
    created_by_resident_id  uuid NOT NULL REFERENCES residents (id),
    visitor_name            varchar(100) NOT NULL CHECK (char_length(btrim(visitor_name)) BETWEEN 2 AND 100),
    visitor_mobile          varchar(10) CHECK (visitor_mobile ~ '^[0-9]{10}$'),
    guest_count             smallint NOT NULL DEFAULT 1 CHECK (guest_count BETWEEN 1 AND 50),
    purpose                 text NOT NULL CHECK (purpose IN ('guest', 'delivery', 'cab', 'service', 'other')),
    code                    char(6) NOT NULL CHECK (code ~ '^[0-9]{6}$'),
    valid_from              timestamptz NOT NULL,
    valid_until             timestamptz NOT NULL,
    max_entries             smallint NOT NULL DEFAULT 1 CHECK (max_entries BETWEEN 1 AND 100),
    entries_used            smallint NOT NULL DEFAULT 0,
    status                  text NOT NULL DEFAULT 'active'
                            CHECK (status IN ('active', 'used', 'expired', 'cancelled')),
    cancelled_at            timestamptz,
    created_at              timestamptz NOT NULL DEFAULT now(),
    updated_at              timestamptz NOT NULL DEFAULT now(),
    created_by              uuid REFERENCES platform.users (id),
    updated_by              uuid REFERENCES platform.users (id),
    CHECK (valid_until > valid_from),
    CHECK (valid_until <= valid_from + interval '30 days'),
    CHECK (entries_used BETWEEN 0 AND max_entries),
    CHECK (status <> 'used' OR entries_used = max_entries),
    CHECK (status <> 'cancelled' OR cancelled_at IS NOT NULL)
);
-- A code identifies one active pass, so the guard's lookup is unambiguous
CREATE UNIQUE INDEX visitor_passes_code_uq ON visitor_passes (code) WHERE status = 'active';
CREATE INDEX visitor_passes_flat_idx  ON visitor_passes (flat_id, valid_from DESC);
CREATE INDEX visitor_passes_valid_idx ON visitor_passes (valid_until) WHERE status = 'active';


-- -----------------------------------------------------------------------------
-- Visits: every arrival at a gate, pre-approved or walk-in
--   approval  pre_approved   came with a pass
--             pending        guard asked the flat; waiting for a resident
--             approved / denied / leave_at_gate   a resident decided
--             no_response    nobody answered in time
--   status    waiting → inside → left, or waiting → turned_away / left_at_gate
-- -----------------------------------------------------------------------------
CREATE TABLE visits (
    id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    gate_id                 uuid NOT NULL REFERENCES gates (id),
    flat_id                 uuid NOT NULL REFERENCES flats (id),
    pass_id                 uuid REFERENCES visitor_passes (id),
    visitor_name            varchar(100) NOT NULL CHECK (char_length(btrim(visitor_name)) BETWEEN 2 AND 100),
    visitor_mobile          varchar(10) CHECK (visitor_mobile ~ '^[0-9]{10}$'),
    visitor_photo_url       text,
    guest_count             smallint NOT NULL DEFAULT 1 CHECK (guest_count BETWEEN 1 AND 50),
    purpose                 text NOT NULL CHECK (purpose IN ('guest', 'delivery', 'cab', 'service', 'other')),
    company                 varchar(60),          -- delivery or cab company
    vehicle_number          varchar(15),
    approval                text NOT NULL CHECK (approval IN
                                ('pre_approved', 'pending', 'approved', 'denied', 'leave_at_gate', 'no_response')),
    decided_by_resident_id  uuid REFERENCES residents (id),
    decided_at              timestamptz,
    status                  text NOT NULL DEFAULT 'waiting'
                            CHECK (status IN ('waiting', 'inside', 'left', 'turned_away', 'left_at_gate')),
    entry_at                timestamptz,
    exit_at                 timestamptz,
    entry_recorded_by       uuid NOT NULL REFERENCES platform.users (id),   -- the guard
    exit_recorded_by        uuid REFERENCES platform.users (id),
    notes                   text,
    created_at              timestamptz NOT NULL DEFAULT now(),
    updated_at              timestamptz NOT NULL DEFAULT now(),
    updated_by              uuid REFERENCES platform.users (id),
    CHECK ((approval = 'pre_approved') = (pass_id IS NOT NULL)),
    CHECK (approval NOT IN ('approved', 'denied', 'leave_at_gate')
           OR (decided_by_resident_id IS NOT NULL AND decided_at IS NOT NULL)),
    CHECK (status <> 'waiting' OR entry_at IS NULL),
    CHECK (status NOT IN ('inside', 'left') OR (entry_at IS NOT NULL AND approval IN ('pre_approved', 'approved'))),
    CHECK (status <> 'left' OR (exit_at IS NOT NULL AND exit_at >= entry_at)),
    CHECK (status <> 'turned_away' OR approval IN ('denied', 'no_response')),
    CHECK (status <> 'left_at_gate' OR approval = 'leave_at_gate')
);
CREATE INDEX visits_inside_idx  ON visits (entry_at) WHERE status = 'inside';     -- "who is inside now"
CREATE INDEX visits_waiting_idx ON visits (created_at) WHERE status = 'waiting';  -- guard's queue
CREATE INDEX visits_flat_idx    ON visits (flat_id, created_at DESC);             -- resident's history
CREATE INDEX visits_mobile_idx  ON visits (visitor_mobile, created_at DESC) WHERE visitor_mobile IS NOT NULL;
CREATE INDEX visits_time_idx    ON visits (created_at DESC);

-- Using a pass: it must be active, valid now, for the same flat, and not used up.
-- The UPDATE locks the pass, so two guards can't let in more people than allowed.
CREATE FUNCTION visits_use_pass() RETURNS trigger
LANGUAGE plpgsql SET search_path FROM CURRENT AS $$
BEGIN
    IF NEW.pass_id IS NULL THEN
        RETURN NEW;
    END IF;
    UPDATE visitor_passes p
       SET entries_used = p.entries_used + 1,
           status = CASE WHEN p.entries_used + 1 >= p.max_entries THEN 'used' ELSE p.status END
     WHERE p.id = NEW.pass_id
       AND p.flat_id = NEW.flat_id
       AND p.status = 'active'
       AND now() BETWEEN p.valid_from AND p.valid_until
       AND p.entries_used < p.max_entries;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'pass is not valid for this flat right now (expired, used up or cancelled)';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER visits_use_pass
    BEFORE INSERT ON visits
    FOR EACH ROW EXECUTE FUNCTION visits_use_pass();


-- -----------------------------------------------------------------------------
-- Blocked visitors (by mobile number)
-- -----------------------------------------------------------------------------
CREATE TABLE blocked_visitors (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    visitor_mobile  varchar(10) NOT NULL CHECK (visitor_mobile ~ '^[0-9]{10}$'),
    visitor_name    varchar(100),
    reason          text NOT NULL,
    is_active       boolean NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES platform.users (id),
    updated_by      uuid REFERENCES platform.users (id)
);
CREATE UNIQUE INDEX blocked_visitors_mobile_uq ON blocked_visitors (visitor_mobile) WHERE is_active;


-- -----------------------------------------------------------------------------
-- Views
-- -----------------------------------------------------------------------------
CREATE VIEW v_visitors_inside AS
SELECT v.id AS visit_id, v.visitor_name, v.guest_count, v.purpose, v.company, v.vehicle_number,
       v.entry_at, g.name AS gate_name, b.name AS block_name, f.flat_number, f.id AS flat_id
  FROM visits v
  JOIN gates  g ON g.id = v.gate_id
  JOIN flats  f ON f.id = v.flat_id
  JOIN blocks b ON b.id = f.block_id
 WHERE v.status = 'inside';


-- -----------------------------------------------------------------------------
-- updated_at triggers
-- -----------------------------------------------------------------------------
DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['gates', 'visitor_passes', 'visits', 'blocked_visitors'] LOOP
        EXECUTE format(
            'CREATE TRIGGER %I BEFORE UPDATE ON %I.%I
                 FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at()',
            t || '_updated_at', current_schema(), t);
    END LOOP;
END;
$$;
