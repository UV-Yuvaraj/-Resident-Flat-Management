-- =============================================================================
-- SMART GATE — Tenant migration 7: Vehicle & Parking (module vehicle_parking)
-- Design: docs/modules/vehicle-parking.md
--
-- Residents' vehicles and stickers, parking slots and who they are allotted to,
-- vehicle movements at the gate, and parking violations.
-- Run with search_path set to the apartment schema. Uses gates and visits (migration 2).
-- =============================================================================

DO $$
BEGIN
    IF current_schema() IS NULL OR current_schema() !~ '^apt_[a-z0-9_]{3,40}$' THEN
        RAISE EXCEPTION 'search_path must start with the apartment schema (apt_...); current schema is %',
            coalesce(current_schema(), '(none)');
    END IF;
END;
$$;


-- Registration numbers are stored in one form: upper case, no spaces or dashes
-- ("ka 01-ab 1234" → "KA01AB1234"), so lookups at the gate always match.
CREATE FUNCTION normalise_registration(p text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT upper(regexp_replace(p, '[^A-Za-z0-9]', '', 'g'));
$$;


CREATE TABLE parking_slots (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code            varchar(20) NOT NULL,              -- "B1-034"
    block_id        uuid REFERENCES blocks (id),
    level_label     varchar(10),                       -- B1, B2, G, open
    slot_type       text NOT NULL CHECK (slot_type IN ('car', 'bike', 'ev', 'visitor', 'accessible')),
    is_covered      boolean NOT NULL DEFAULT true,
    status          text NOT NULL DEFAULT 'available' CHECK (status IN ('available', 'allotted', 'blocked')),
    is_active       boolean NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES platform.users (id),
    updated_by      uuid REFERENCES platform.users (id)
);
CREATE UNIQUE INDEX parking_slots_code_uq ON parking_slots (lower(code));

CREATE TABLE vehicles (
    id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    flat_id                 uuid NOT NULL REFERENCES flats (id),
    owner_resident_id       uuid REFERENCES residents (id),
    registration_number     varchar(20) NOT NULL CHECK (registration_number ~ '^[A-Z0-9]{4,12}$'),
    vehicle_type            text NOT NULL CHECK (vehicle_type IN ('car', 'bike', 'scooter', 'ev_car', 'ev_bike', 'cycle', 'other')),
    make                    varchar(40),
    model                   varchar(40),
    colour                  varchar(30),
    sticker_number          varchar(20),
    rc_document_url         text,
    status                  text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'removed')),
    created_at              timestamptz NOT NULL DEFAULT now(),
    updated_at              timestamptz NOT NULL DEFAULT now(),
    created_by              uuid REFERENCES platform.users (id),
    updated_by              uuid REFERENCES platform.users (id)
);
CREATE UNIQUE INDEX vehicles_registration_uq ON vehicles (registration_number) WHERE status = 'active';
CREATE UNIQUE INDEX vehicles_sticker_uq      ON vehicles (sticker_number) WHERE sticker_number IS NOT NULL AND status = 'active';
CREATE INDEX vehicles_flat_idx ON vehicles (flat_id) WHERE status = 'active';

CREATE FUNCTION vehicles_normalise() RETURNS trigger
LANGUAGE plpgsql SET search_path FROM CURRENT AS $$
BEGIN
    NEW.registration_number := normalise_registration(NEW.registration_number);
    RETURN NEW;
END;
$$;
CREATE TRIGGER vehicles_a_normalise
    BEFORE INSERT OR UPDATE OF registration_number ON vehicles
    FOR EACH ROW EXECUTE FUNCTION vehicles_normalise();

-- A slot allotted to a flat (and optionally a vehicle) for a period
CREATE TABLE slot_allotments (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    slot_id         uuid NOT NULL REFERENCES parking_slots (id),
    flat_id         uuid NOT NULL REFERENCES flats (id),
    vehicle_id      uuid REFERENCES vehicles (id),
    start_date      date NOT NULL DEFAULT current_date,
    end_date        date,
    monthly_fee     numeric(12,2) NOT NULL DEFAULT 0 CHECK (monthly_fee >= 0),   -- billed by Accounting & Finance
    status          text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'ended')),
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES platform.users (id),
    updated_by      uuid REFERENCES platform.users (id),
    CHECK (end_date IS NULL OR end_date >= start_date),
    CHECK (status <> 'ended' OR end_date IS NOT NULL)
);
-- One active allotment per slot
CREATE UNIQUE INDEX slot_allotments_active_uq ON slot_allotments (slot_id) WHERE status = 'active';
CREATE INDEX slot_allotments_flat_idx ON slot_allotments (flat_id) WHERE status = 'active';

-- Keep the slot's status in step with its allotment; refuse blocked or visitor slots
CREATE FUNCTION slot_allotments_sync() RETURNS trigger
LANGUAGE plpgsql SET search_path FROM CURRENT AS $$
BEGIN
    IF NEW.status = 'active' THEN
        IF EXISTS (SELECT 1 FROM parking_slots s WHERE s.id = NEW.slot_id
                    AND (s.status = 'blocked' OR NOT s.is_active OR s.slot_type = 'visitor')) THEN
            RAISE EXCEPTION 'this slot is blocked, inactive or reserved for visitors';
        END IF;
        UPDATE parking_slots SET status = 'allotted' WHERE id = NEW.slot_id;
    ELSE
        UPDATE parking_slots SET status = 'available' WHERE id = NEW.slot_id AND status = 'allotted';
    END IF;
    RETURN NULL;
END;
$$;
CREATE TRIGGER slot_allotments_sync
    AFTER INSERT OR UPDATE OF status ON slot_allotments
    FOR EACH ROW EXECUTE FUNCTION slot_allotments_sync();


-- Vehicles in and out at the gate (residents' and visitors')
CREATE TABLE vehicle_movements (
    id                      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    registration_number     varchar(20) NOT NULL,
    vehicle_id              uuid REFERENCES vehicles (id),   -- matched resident vehicle, if any
    visit_id                uuid REFERENCES visits (id),     -- a visitor's vehicle
    gate_id                 uuid REFERENCES gates (id),
    direction               text NOT NULL CHECK (direction IN ('in', 'out')),
    recorded_at             timestamptz NOT NULL DEFAULT now(),
    recorded_by             uuid NOT NULL REFERENCES platform.users (id),
    CHECK (vehicle_id IS NULL OR visit_id IS NULL)
);
CREATE INDEX vehicle_movements_reg_idx  ON vehicle_movements (registration_number, recorded_at DESC);
CREATE INDEX vehicle_movements_time_idx ON vehicle_movements (recorded_at DESC);

CREATE FUNCTION vehicle_movements_match() RETURNS trigger
LANGUAGE plpgsql SET search_path FROM CURRENT AS $$
BEGIN
    NEW.registration_number := normalise_registration(NEW.registration_number);
    IF NEW.vehicle_id IS NULL AND NEW.visit_id IS NULL THEN
        NEW.vehicle_id := (SELECT v.id FROM vehicles v
                            WHERE v.registration_number = NEW.registration_number AND v.status = 'active');
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER vehicle_movements_match
    BEFORE INSERT ON vehicle_movements
    FOR EACH ROW EXECUTE FUNCTION vehicle_movements_match();


CREATE TABLE parking_violations (
    id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    registration_number     varchar(20) NOT NULL,
    vehicle_id              uuid REFERENCES vehicles (id),
    slot_id                 uuid REFERENCES parking_slots (id),
    violation_type          text NOT NULL CHECK (violation_type IN
                                ('wrong_slot', 'no_sticker', 'blocking', 'visitor_overstay', 'other')),
    photo_url               text,
    notes                   text,
    reported_by             uuid NOT NULL REFERENCES platform.users (id),
    status                  text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'resolved', 'dismissed')),
    resolved_by             uuid REFERENCES platform.users (id),
    resolved_at             timestamptz,
    resolution_note         text,
    fine_bill_id            uuid REFERENCES bills (id),
    created_at              timestamptz NOT NULL DEFAULT now(),
    updated_at              timestamptz NOT NULL DEFAULT now(),
    CHECK (status = 'open' OR (resolved_by IS NOT NULL AND resolved_at IS NOT NULL))
);
CREATE INDEX parking_violations_open_idx ON parking_violations (created_at) WHERE status = 'open';

CREATE FUNCTION parking_violations_match() RETURNS trigger
LANGUAGE plpgsql SET search_path FROM CURRENT AS $$
BEGIN
    NEW.registration_number := normalise_registration(NEW.registration_number);
    IF NEW.vehicle_id IS NULL THEN
        NEW.vehicle_id := (SELECT v.id FROM vehicles v
                            WHERE v.registration_number = NEW.registration_number AND v.status = 'active');
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER parking_violations_match
    BEFORE INSERT ON parking_violations
    FOR EACH ROW EXECUTE FUNCTION parking_violations_match();


-- Who owns this vehicle? (guard lookup; no mobile numbers)
CREATE VIEW v_vehicle_lookup AS
SELECT v.registration_number, v.vehicle_type, v.make, v.model, v.colour, v.sticker_number,
       b.name AS block_name, f.flat_number, f.id AS flat_id,
       s.code AS allotted_slot
  FROM vehicles v
  JOIN flats  f ON f.id = v.flat_id
  JOIN blocks b ON b.id = f.block_id
  LEFT JOIN slot_allotments sa ON sa.vehicle_id = v.id AND sa.status = 'active'
  LEFT JOIN parking_slots   s  ON s.id = sa.slot_id
 WHERE v.status = 'active';


DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['parking_slots', 'vehicles', 'slot_allotments', 'parking_violations'] LOOP
        EXECUTE format(
            'CREATE TRIGGER %I BEFORE UPDATE ON %I.%I
                 FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at()',
            t || '_updated_at', current_schema(), t);
    END LOOP;
END;
$$;
