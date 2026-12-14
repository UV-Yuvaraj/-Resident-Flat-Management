-- =============================================================================
-- SMART GATE — Migration 6: Amenities & Facility Booking (module amenities_booking)
-- Design: docs/modules/amenities-booking.md
--
-- Clubhouse, gym, pool, party hall, courts … booked by residents in slots or whole days.
-- A booking fee can be billed through Accounting & Finance (bills from migration 3).
-- Follows the apartment-table conventions in migration 1.
-- =============================================================================

BEGIN;
SET LOCAL search_path TO app;


CREATE TABLE amenities (
    id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id              uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    name                    varchar(80) NOT NULL,
    description             text,
    location                varchar(100),
    photo_url               text,
    capacity                smallint NOT NULL DEFAULT 1 CHECK (capacity BETWEEN 1 AND 1000),
                            -- 1 = one booking at a time (party hall); more = shared (gym, pool)
    booking_unit            text NOT NULL DEFAULT 'slot' CHECK (booking_unit IN ('slot', 'day')),
    slot_minutes            smallint CHECK (slot_minutes IN (15, 30, 45, 60, 90, 120, 180, 240)),
    open_time               time NOT NULL DEFAULT '06:00',
    close_time              time NOT NULL DEFAULT '22:00',
    advance_days            smallint NOT NULL DEFAULT 30 CHECK (advance_days BETWEEN 0 AND 365),
    max_bookings_per_month  smallint CHECK (max_bookings_per_month BETWEEN 1 AND 100),   -- per flat
    fee                     numeric(12,2) NOT NULL DEFAULT 0 CHECK (fee >= 0),
    deposit                 numeric(12,2) NOT NULL DEFAULT 0 CHECK (deposit >= 0),
    requires_approval       boolean NOT NULL DEFAULT false,
    rules                   text,
    is_active               boolean NOT NULL DEFAULT true,
    created_at              timestamptz NOT NULL DEFAULT now(),
    updated_at              timestamptz NOT NULL DEFAULT now(),
    created_by              uuid REFERENCES users (id),
    updated_by              uuid REFERENCES users (id),
    UNIQUE (society_id, id),
    CHECK (close_time > open_time),
    CHECK ((booking_unit = 'slot') = (slot_minutes IS NOT NULL))
);
CREATE UNIQUE INDEX amenities_name_uq ON amenities (society_id, lower(name));

-- Closed for maintenance or a society event
CREATE TABLE amenity_closures (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    amenity_id      uuid NOT NULL,
    starts_at       timestamptz NOT NULL,
    ends_at         timestamptz NOT NULL,
    reason          text NOT NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    FOREIGN KEY (society_id, amenity_id) REFERENCES amenities (society_id, id),
    CHECK (ends_at > starts_at)
);
CREATE INDEX amenity_closures_idx ON amenity_closures (amenity_id, starts_at);

CREATE TABLE amenity_bookings (
    id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id              uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    booking_number          varchar(30) NOT NULL,
    amenity_id              uuid NOT NULL,
    flat_id                 uuid NOT NULL,
    booked_by_resident_id   uuid NOT NULL,
    starts_at               timestamptz NOT NULL,
    ends_at                 timestamptz NOT NULL,
    guest_count             smallint NOT NULL DEFAULT 1 CHECK (guest_count BETWEEN 1 AND 1000),
    purpose                 varchar(150),
    status                  text NOT NULL DEFAULT 'confirmed' CHECK (status IN
                                ('pending', 'confirmed', 'rejected', 'cancelled', 'completed', 'no_show')),
    fee                     numeric(12,2) NOT NULL DEFAULT 0 CHECK (fee >= 0),
    deposit                 numeric(12,2) NOT NULL DEFAULT 0 CHECK (deposit >= 0),
    bill_id                 uuid,                              -- fee billed through Accounting & Finance
    decided_by              uuid REFERENCES users (id),
    decided_at              timestamptz,
    decision_reason         text,
    cancelled_at            timestamptz,
    cancel_reason           text,
    created_at              timestamptz NOT NULL DEFAULT now(),
    updated_at              timestamptz NOT NULL DEFAULT now(),
    created_by              uuid REFERENCES users (id),
    updated_by              uuid REFERENCES users (id),
    FOREIGN KEY (society_id, amenity_id)            REFERENCES amenities (society_id, id),
    FOREIGN KEY (society_id, flat_id)               REFERENCES flats (society_id, id),
    FOREIGN KEY (society_id, booked_by_resident_id) REFERENCES residents (society_id, id),
    FOREIGN KEY (society_id, bill_id)               REFERENCES bills (society_id, id),
    UNIQUE (society_id, booking_number),
    CHECK (ends_at > starts_at),
    CHECK (status <> 'rejected' OR decision_reason IS NOT NULL),
    CHECK (status <> 'cancelled' OR cancelled_at IS NOT NULL)
);
CREATE INDEX amenity_bookings_time_idx ON amenity_bookings (amenity_id, starts_at)
    WHERE status IN ('pending', 'confirmed');
CREATE INDEX amenity_bookings_flat_idx ON amenity_bookings (flat_id, starts_at DESC);

-- Booking rules: the amenity is active and open, not closed, booked within the advance
-- window, and not over capacity at any moment of the booking. The amenity row is
-- locked so two residents can't take the last place at the same time.
CREATE FUNCTION amenity_bookings_check() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
DECLARE
    a       amenities%ROWTYPE;
    v_used  integer;
BEGIN
    IF NEW.status NOT IN ('pending', 'confirmed') THEN
        RETURN NEW;
    END IF;
    IF TG_OP = 'UPDATE' AND OLD.status IN ('pending', 'confirmed')
       AND NEW.starts_at = OLD.starts_at AND NEW.ends_at = OLD.ends_at
       AND NEW.guest_count <= OLD.guest_count THEN
        RETURN NEW;                       -- status change only (pending → confirmed)
    END IF;

    SELECT * INTO a FROM amenities WHERE id = NEW.amenity_id FOR UPDATE;
    IF NOT a.is_active THEN
        RAISE EXCEPTION '% is not available for booking', a.name;
    END IF;
    IF NEW.starts_at::time < a.open_time OR NEW.ends_at::time > a.close_time
       OR NEW.starts_at::date <> NEW.ends_at::date THEN
        IF a.booking_unit = 'slot' THEN
            RAISE EXCEPTION '% is open from % to %', a.name, a.open_time, a.close_time;
        END IF;
    END IF;
    IF TG_OP = 'INSERT' AND NEW.starts_at > now() + make_interval(days => a.advance_days) THEN
        RAISE EXCEPTION '% can be booked at most % days ahead', a.name, a.advance_days;
    END IF;
    IF EXISTS (SELECT 1 FROM amenity_closures c
                WHERE c.amenity_id = NEW.amenity_id
                  AND c.starts_at < NEW.ends_at AND c.ends_at > NEW.starts_at) THEN
        RAISE EXCEPTION '% is closed during that time', a.name;
    END IF;

    SELECT coalesce(sum(b.guest_count), 0) INTO v_used
      FROM amenity_bookings b
     WHERE b.amenity_id = NEW.amenity_id
       AND b.status IN ('pending', 'confirmed')
       AND b.id <> NEW.id
       AND b.starts_at < NEW.ends_at AND b.ends_at > NEW.starts_at;
    IF a.capacity = 1 AND v_used > 0 THEN
        RAISE EXCEPTION '% is already booked for that time', a.name;
    ELSIF a.capacity > 1 AND v_used + NEW.guest_count > a.capacity THEN
        RAISE EXCEPTION 'only % places left in % for that time', a.capacity - v_used, a.name;
    END IF;

    IF TG_OP = 'INSERT' AND a.max_bookings_per_month IS NOT NULL
       AND (SELECT count(*) FROM amenity_bookings b
             WHERE b.amenity_id = NEW.amenity_id AND b.flat_id = NEW.flat_id
               AND b.status IN ('pending', 'confirmed', 'completed')
               AND date_trunc('month', b.starts_at) = date_trunc('month', NEW.starts_at))
           >= a.max_bookings_per_month THEN
        RAISE EXCEPTION 'this flat has used its % bookings of % for that month', a.max_bookings_per_month, a.name;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER amenity_bookings_check
    BEFORE INSERT OR UPDATE ON amenity_bookings
    FOR EACH ROW EXECUTE FUNCTION amenity_bookings_check();

-- Booking number (BKG/2026-27/00001) and pending status when the amenity needs approval
CREATE FUNCTION amenity_bookings_defaults() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
BEGIN
    IF NEW.booking_number IS NULL THEN
        NEW.booking_number := next_document_number(NEW.society_id, 'booking', 'BKG', current_date);
    END IF;
    IF (SELECT requires_approval FROM amenities WHERE id = NEW.amenity_id) THEN
        NEW.status := 'pending';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER amenity_bookings_a_defaults        -- named to run before amenity_bookings_check
    BEFORE INSERT ON amenity_bookings
    FOR EACH ROW EXECUTE FUNCTION amenity_bookings_defaults();


-- -----------------------------------------------------------------------------
-- updated_at triggers and isolation
-- -----------------------------------------------------------------------------
DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['amenities', 'amenity_bookings'] LOOP
        EXECUTE format(
            'CREATE TRIGGER %I BEFORE UPDATE ON app.%I
                 FOR EACH ROW EXECUTE FUNCTION app.set_updated_at()',
            t || '_updated_at', t);
    END LOOP;
END;
$$;

SELECT enable_society_isolation(t::regclass)
  FROM unnest(ARRAY['amenities', 'amenity_closures', 'amenity_bookings']) AS t;

SELECT check_society_isolation();
INSERT INTO schema_migrations (version, name) VALUES (6, 'amenities_booking');

COMMIT;
