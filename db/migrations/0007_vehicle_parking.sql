-- =============================================================================
-- SMART GATE — Migration 7: Vehicle & Parking (module vehicle_parking)
-- Design: docs/modules/vehicle-parking.md
--
-- Residents' vehicles and stickers, parking slots and who they are allotted to,
-- vehicle movements at the gate, and parking violations.
-- Uses gates and visits (migration 2). Follows the apartment-table conventions in migration 1.
-- =============================================================================

BEGIN;
SET LOCAL search_path TO app;


-- Registration numbers are stored in one form: upper case, no spaces or dashes
-- ("ka 01-ab 1234" → "KA01AB1234"), so lookups at the gate always match.
CREATE FUNCTION normalise_registration(p text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT upper(regexp_replace(p, '[^A-Za-z0-9]', '', 'g'));
$$;


CREATE TABLE parking_slots (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    code            varchar(20) NOT NULL,              -- "B1-034"
    block_id        uuid,
    level_label     varchar(10),                       -- B1, B2, G, open
    slot_type       text NOT NULL CHECK (slot_type IN ('car', 'bike', 'ev', 'visitor', 'accessible')),
    is_covered      boolean NOT NULL DEFAULT true,
    status          text NOT NULL DEFAULT 'available' CHECK (status IN ('available', 'allotted', 'blocked')),
    is_active       boolean NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    updated_by      uuid REFERENCES users (id),
    FOREIGN KEY (society_id, block_id) REFERENCES blocks (society_id, id),
    UNIQUE (society_id, id)
);
CREATE UNIQUE INDEX parking_slots_code_uq ON parking_slots (society_id, lower(code));

CREATE TABLE vehicles (
    id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id              uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    flat_id                 uuid NOT NULL,
    owner_resident_id       uuid,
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
    created_by              uuid REFERENCES users (id),
    updated_by              uuid REFERENCES users (id),
    FOREIGN KEY (society_id, flat_id)           REFERENCES flats (society_id, id),
    FOREIGN KEY (society_id, owner_resident_id) REFERENCES residents (society_id, id),
    UNIQUE (society_id, id)
);
CREATE UNIQUE INDEX vehicles_registration_uq ON vehicles (society_id, registration_number) WHERE status = 'active';
CREATE UNIQUE INDEX vehicles_sticker_uq      ON vehicles (society_id, sticker_number)
    WHERE sticker_number IS NOT NULL AND status = 'active';
CREATE INDEX vehicles_flat_idx ON vehicles (flat_id) WHERE status = 'active';

CREATE FUNCTION vehicles_normalise() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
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
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    slot_id         uuid NOT NULL,
    flat_id         uuid NOT NULL,
    vehicle_id      uuid,
    start_date      date NOT NULL DEFAULT current_date,
    end_date        date,
    monthly_fee     numeric(12,2) NOT NULL DEFAULT 0 CHECK (monthly_fee >= 0),   -- billed by Accounting & Finance
    status          text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'ended')),
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    updated_by      uuid REFERENCES users (id),
    FOREIGN KEY (society_id, slot_id)    REFERENCES parking_slots (society_id, id),
    FOREIGN KEY (society_id, flat_id)    REFERENCES flats (society_id, id),
    FOREIGN KEY (society_id, vehicle_id) REFERENCES vehicles (society_id, id),
    CHECK (end_date IS NULL OR end_date >= start_date),
    CHECK (status <> 'ended' OR end_date IS NOT NULL)
);
-- One active allotment per slot
CREATE UNIQUE INDEX slot_allotments_active_uq ON slot_allotments (slot_id) WHERE status = 'active';
CREATE INDEX slot_allotments_flat_idx ON slot_allotments (flat_id) WHERE status = 'active';

-- Keep the slot's status in step with its allotment; refuse blocked or visitor slots
CREATE FUNCTION slot_allotments_sync() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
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
    id                      bigint GENERATED ALWAYS AS IDENTITY,
    society_id              uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    registration_number     varchar(20) NOT NULL,
    vehicle_id              uuid,                     -- matched resident vehicle, if any
    visit_id                uuid,                     -- a visitor's vehicle
    visit_created_at        timestamptz,              -- partition key of visits for composite FK
    gate_id                 uuid,
    direction               text NOT NULL CHECK (direction IN ('in', 'out')),
    recorded_at             timestamptz NOT NULL DEFAULT now(),
    recorded_by             uuid NOT NULL REFERENCES users (id),
    PRIMARY KEY (id, recorded_at),
    FOREIGN KEY (society_id, vehicle_id)               REFERENCES vehicles (society_id, id),
    FOREIGN KEY (society_id, visit_id, visit_created_at) REFERENCES visits (society_id, id, created_at),
    FOREIGN KEY (society_id, gate_id)                  REFERENCES gates (society_id, id),
    CHECK (vehicle_id IS NULL OR visit_id IS NULL),
    CHECK ((visit_id IS NULL) = (visit_created_at IS NULL))
) PARTITION BY RANGE (recorded_at);
CREATE INDEX vehicle_movements_reg_idx  ON vehicle_movements (society_id, registration_number, recorded_at DESC);
CREATE INDEX vehicle_movements_time_idx ON vehicle_movements (society_id, recorded_at DESC);
CREATE INDEX vehicle_movements_brin_idx ON vehicle_movements USING brin (recorded_at);
SELECT ensure_monthly_partitions('vehicle_movements', 1, 3);

CREATE FUNCTION vehicle_movements_match() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
BEGIN
    NEW.registration_number := normalise_registration(NEW.registration_number);
    IF NEW.visit_id IS NOT NULL AND NEW.visit_created_at IS NULL THEN
        SELECT v.created_at INTO NEW.visit_created_at
          FROM visits v
         WHERE v.society_id = NEW.society_id AND v.id = NEW.visit_id
         ORDER BY v.created_at DESC LIMIT 1;
    END IF;
    IF NEW.vehicle_id IS NULL AND NEW.visit_id IS NULL THEN
        NEW.vehicle_id := (SELECT v.id FROM vehicles v
                            WHERE v.society_id = NEW.society_id
                              AND v.registration_number = NEW.registration_number
                              AND v.status = 'active');
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER vehicle_movements_match
    BEFORE INSERT ON vehicle_movements
    FOR EACH ROW EXECUTE FUNCTION vehicle_movements_match();


CREATE TABLE parking_violations (
    id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id              uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    registration_number     varchar(20) NOT NULL,
    vehicle_id              uuid,
    slot_id                 uuid,
    violation_type          text NOT NULL CHECK (violation_type IN
                                ('wrong_slot', 'no_sticker', 'blocking', 'visitor_overstay', 'other')),
    photo_url               text,
    notes                   text,
    reported_by             uuid NOT NULL REFERENCES users (id),
    status                  text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'resolved', 'dismissed')),
    resolved_by             uuid REFERENCES users (id),
    resolved_at             timestamptz,
    resolution_note         text,
    fine_bill_id            uuid,
    created_at              timestamptz NOT NULL DEFAULT now(),
    updated_at              timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY (society_id, vehicle_id)   REFERENCES vehicles (society_id, id),
    FOREIGN KEY (society_id, slot_id)      REFERENCES parking_slots (society_id, id),
    FOREIGN KEY (society_id, fine_bill_id) REFERENCES bills (society_id, id),
    CHECK (status = 'open' OR (resolved_by IS NOT NULL AND resolved_at IS NOT NULL))
);
CREATE INDEX parking_violations_open_idx ON parking_violations (society_id, created_at) WHERE status = 'open';

CREATE FUNCTION parking_violations_match() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
BEGIN
    NEW.registration_number := normalise_registration(NEW.registration_number);
    IF NEW.vehicle_id IS NULL THEN
        NEW.vehicle_id := (SELECT v.id FROM vehicles v
                            WHERE v.society_id = NEW.society_id
                              AND v.registration_number = NEW.registration_number
                              AND v.status = 'active');
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER parking_violations_match
    BEFORE INSERT ON parking_violations
    FOR EACH ROW EXECUTE FUNCTION parking_violations_match();


-- Who owns this vehicle? (guard lookup; no mobile numbers)
CREATE VIEW v_vehicle_lookup WITH (security_invoker = true) AS
SELECT v.registration_number, v.vehicle_type, v.make, v.model, v.colour, v.sticker_number,
       b.name AS block_name, f.flat_number, f.id AS flat_id,
       s.code AS allotted_slot
  FROM vehicles v
  JOIN flats  f ON f.id = v.flat_id
  JOIN blocks b ON b.id = f.block_id
  LEFT JOIN slot_allotments sa ON sa.vehicle_id = v.id AND sa.status = 'active'
  LEFT JOIN parking_slots   s  ON s.id = sa.slot_id
 WHERE v.status = 'active';


-- -----------------------------------------------------------------------------
-- updated_at triggers and isolation
-- -----------------------------------------------------------------------------
DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['parking_slots', 'vehicles', 'slot_allotments', 'parking_violations'] LOOP
        EXECUTE format(
            'CREATE TRIGGER %I BEFORE UPDATE ON app.%I
                 FOR EACH ROW EXECUTE FUNCTION app.set_updated_at()',
            t || '_updated_at', t);
    END LOOP;
END;
$$;

SELECT enable_society_isolation(t::regclass)
  FROM unnest(ARRAY['parking_slots', 'vehicles', 'slot_allotments', 'vehicle_movements',
                    'parking_violations']) AS t;

SELECT check_society_isolation();
INSERT INTO schema_migrations (version, name) VALUES (7, 'vehicle_parking');

COMMIT;
