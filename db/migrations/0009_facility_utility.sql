-- =============================================================================
-- SMART GATE — Migration 9: Facility & Utility (module facility_utility)
-- Design: docs/modules/facility-utility.md
--
-- Society assets (lifts, pumps, generators …) with preventive maintenance, and
-- water / electricity / gas meters with readings and tariffs for usage billing.
-- Links to vendors (migration 5), tickets (migration 4) and expenses and bills
-- (migration 3). Follows the apartment-table conventions in migration 1.
-- =============================================================================

BEGIN;
SET LOCAL search_path TO app;


-- -----------------------------------------------------------------------------
-- Assets and preventive maintenance
-- -----------------------------------------------------------------------------
CREATE TABLE assets (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id          uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    asset_code          varchar(30) NOT NULL,             -- "LIFT-A-1"
    name                varchar(100) NOT NULL,
    category            text NOT NULL CHECK (category IN
                            ('lift', 'generator', 'pump', 'transformer', 'fire_safety', 'cctv',
                             'intercom', 'stp', 'solar', 'gym_equipment', 'other')),
    block_id            uuid,
    location            varchar(100),
    make                varchar(60),
    model               varchar(60),
    serial_number       varchar(60),
    installed_on        date,
    warranty_until      date,
    amc_vendor_id       uuid,
    amc_until           date,
    status              text NOT NULL DEFAULT 'working' CHECK (status IN ('working', 'under_repair', 'retired')),
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    created_by          uuid REFERENCES users (id),
    updated_by          uuid REFERENCES users (id),
    FOREIGN KEY (society_id, block_id)      REFERENCES blocks (society_id, id),
    FOREIGN KEY (society_id, amc_vendor_id) REFERENCES vendors (society_id, id),
    UNIQUE (society_id, id),
    CHECK (warranty_until IS NULL OR installed_on IS NULL OR warranty_until >= installed_on)
);
CREATE UNIQUE INDEX assets_code_uq ON assets (society_id, lower(asset_code));
CREATE INDEX assets_amc_idx ON assets (society_id, amc_until) WHERE status <> 'retired';

CREATE TABLE maintenance_schedules (
    id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id              uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    asset_id                uuid NOT NULL,
    title                   varchar(120) NOT NULL,       -- "Monthly lift inspection"
    frequency               text NOT NULL CHECK (frequency IN
                                ('daily', 'weekly', 'monthly', 'quarterly', 'half_yearly', 'yearly')),
    next_due_on             date NOT NULL,
    assigned_to_user_id     uuid REFERENCES users (id),
    vendor_id               uuid,
    checklist               jsonb NOT NULL DEFAULT '[]' CHECK (jsonb_typeof(checklist) = 'array'),
    is_active               boolean NOT NULL DEFAULT true,
    created_at              timestamptz NOT NULL DEFAULT now(),
    updated_at              timestamptz NOT NULL DEFAULT now(),
    created_by              uuid REFERENCES users (id),
    updated_by              uuid REFERENCES users (id),
    FOREIGN KEY (society_id, asset_id)  REFERENCES assets (society_id, id),
    FOREIGN KEY (society_id, vendor_id) REFERENCES vendors (society_id, id),
    UNIQUE (society_id, id)
);
CREATE INDEX maintenance_schedules_due_idx ON maintenance_schedules (society_id, next_due_on) WHERE is_active;

CREATE TABLE maintenance_logs (
    id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id              uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    asset_id                uuid NOT NULL,
    schedule_id             uuid,
    ticket_id               uuid,                        -- a breakdown raised in Helpdesk
    work_type               text NOT NULL CHECK (work_type IN ('preventive', 'breakdown', 'inspection')),
    performed_on            date NOT NULL,
    performed_by_user_id    uuid REFERENCES users (id),
    vendor_id               uuid,
    checklist_result        jsonb,
    notes                   text,
    cost                    numeric(12,2) CHECK (cost >= 0),
    expense_id              uuid,                        -- cost recorded in Accounting
    attachment_url          text,
    created_at              timestamptz NOT NULL DEFAULT now(),
    created_by              uuid REFERENCES users (id),
    FOREIGN KEY (society_id, asset_id)    REFERENCES assets (society_id, id),
    FOREIGN KEY (society_id, schedule_id) REFERENCES maintenance_schedules (society_id, id),
    FOREIGN KEY (society_id, ticket_id)   REFERENCES tickets (society_id, id),
    FOREIGN KEY (society_id, vendor_id)   REFERENCES vendors (society_id, id),
    FOREIGN KEY (society_id, expense_id)  REFERENCES expenses (society_id, id),
    CHECK (performed_by_user_id IS NOT NULL OR vendor_id IS NOT NULL),
    CHECK (work_type <> 'preventive' OR schedule_id IS NOT NULL)
);
CREATE INDEX maintenance_logs_asset_idx ON maintenance_logs (asset_id, performed_on DESC);

-- Logging work on a schedule moves its next due date to one period after the work.
-- An old job entered late never moves the date backwards.
CREATE FUNCTION maintenance_logs_advance() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
BEGIN
    IF NEW.schedule_id IS NOT NULL THEN
        UPDATE maintenance_schedules s
           SET next_due_on = greatest(
                   s.next_due_on,
                   (NEW.performed_on + CASE s.frequency
                        WHEN 'daily'       THEN interval '1 day'
                        WHEN 'weekly'      THEN interval '7 days'
                        WHEN 'monthly'     THEN interval '1 month'
                        WHEN 'quarterly'   THEN interval '3 months'
                        WHEN 'half_yearly' THEN interval '6 months'
                        WHEN 'yearly'      THEN interval '1 year'
                    END)::date)
         WHERE s.id = NEW.schedule_id;
    END IF;
    RETURN NULL;
END;
$$;
CREATE TRIGGER maintenance_logs_advance
    AFTER INSERT ON maintenance_logs
    FOR EACH ROW EXECUTE FUNCTION maintenance_logs_advance();


-- -----------------------------------------------------------------------------
-- Meters, readings and tariffs
-- -----------------------------------------------------------------------------
CREATE TABLE meters (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    meter_number    varchar(40) NOT NULL,
    utility         text NOT NULL CHECK (utility IN ('water', 'electricity', 'gas', 'dg_backup')),
    scope           text NOT NULL CHECK (scope IN ('flat', 'common')),
    flat_id         uuid,
    location        varchar(100),
    multiplier      numeric(8,3) NOT NULL DEFAULT 1 CHECK (multiplier > 0),
    unit            varchar(10) NOT NULL DEFAULT 'kWh',          -- kWh, kL, m3
    is_active       boolean NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    updated_by      uuid REFERENCES users (id),
    FOREIGN KEY (society_id, flat_id) REFERENCES flats (society_id, id),
    UNIQUE (society_id, id),
    CHECK ((scope = 'flat') = (flat_id IS NOT NULL))
);
CREATE UNIQUE INDEX meters_number_uq ON meters (society_id, utility, lower(meter_number));
CREATE INDEX meters_flat_idx ON meters (flat_id) WHERE is_active;

CREATE TABLE meter_readings (
    id              uuid NOT NULL DEFAULT gen_random_uuid(),
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    meter_id        uuid NOT NULL,
    reading_date    date NOT NULL,
    reading         numeric(14,3) NOT NULL CHECK (reading >= 0),
    consumption     numeric(14,3),            -- (reading − previous reading) × multiplier; set by trigger
    is_meter_reset  boolean NOT NULL DEFAULT false,   -- meter replaced or rolled over
    is_estimated    boolean NOT NULL DEFAULT false,
    photo_url       text,
    bill_id         uuid,                              -- billed through Accounting & Finance
    recorded_by     uuid NOT NULL REFERENCES users (id),
    created_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (id, reading_date),
    FOREIGN KEY (society_id, meter_id) REFERENCES meters (society_id, id),
    FOREIGN KEY (society_id, bill_id)  REFERENCES bills (society_id, id),
    UNIQUE (meter_id, reading_date)
) PARTITION BY RANGE (reading_date);
CREATE INDEX meter_readings_unbilled_idx ON meter_readings (meter_id, reading_date) WHERE bill_id IS NULL;
CREATE INDEX meter_readings_brin_idx     ON meter_readings USING brin (reading_date);
SELECT ensure_monthly_partitions('meter_readings', 1, 3);

-- Consumption from the previous reading; a lower reading is refused unless it is a reset
CREATE FUNCTION meter_readings_consumption() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
DECLARE
    v_prev numeric(14,3);
    v_mult numeric(8,3);
BEGIN
    SELECT r.reading INTO v_prev FROM meter_readings r
     WHERE r.meter_id = NEW.meter_id AND r.reading_date < NEW.reading_date
     ORDER BY r.reading_date DESC LIMIT 1;
    SELECT m.multiplier INTO v_mult FROM meters m WHERE m.id = NEW.meter_id;
    IF v_prev IS NULL OR NEW.is_meter_reset THEN
        NEW.consumption := NULL;                -- first reading, or a new meter
    ELSIF NEW.reading < v_prev THEN
        RAISE EXCEPTION 'reading % is lower than the previous reading %; mark it as a meter reset if the meter was replaced',
            NEW.reading, v_prev;
    ELSE
        NEW.consumption := (NEW.reading - v_prev) * v_mult;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER meter_readings_consumption
    BEFORE INSERT ON meter_readings
    FOR EACH ROW EXECUTE FUNCTION meter_readings_consumption();

-- Slab tariffs for billing usage: units from slab_from up to slab_to cost rate each
CREATE TABLE utility_tariffs (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    utility         text NOT NULL CHECK (utility IN ('water', 'electricity', 'gas', 'dg_backup')),
    slab_from       numeric(14,3) NOT NULL DEFAULT 0 CHECK (slab_from >= 0),
    slab_to         numeric(14,3),              -- NULL = no upper limit
    rate            numeric(10,4) NOT NULL CHECK (rate >= 0),
    fixed_charge    numeric(12,2) NOT NULL DEFAULT 0 CHECK (fixed_charge >= 0),
    effective_from  date NOT NULL,
    effective_to    date,
    created_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    CHECK (slab_to IS NULL OR slab_to > slab_from),
    CHECK (effective_to IS NULL OR effective_to >= effective_from),
    UNIQUE (society_id, utility, effective_from, slab_from)
);


-- -----------------------------------------------------------------------------
-- Views
-- -----------------------------------------------------------------------------
CREATE VIEW v_maintenance_due WITH (security_invoker = true) AS
SELECT s.id AS schedule_id, s.title, s.frequency, s.next_due_on,
       s.next_due_on < current_date AS is_overdue,
       a.id AS asset_id, a.asset_code, a.name AS asset_name, a.category, s.assigned_to_user_id
  FROM maintenance_schedules s
  JOIN assets a ON a.id = s.asset_id
 WHERE s.is_active AND a.status <> 'retired';

CREATE VIEW v_monthly_consumption WITH (security_invoker = true) AS
SELECT m.id AS meter_id, m.utility, m.scope, m.flat_id,
       date_trunc('month', r.reading_date)::date AS month,
       sum(r.consumption) AS consumption, m.unit
  FROM meter_readings r
  JOIN meters m ON m.id = r.meter_id
 WHERE r.consumption IS NOT NULL
 GROUP BY m.id, m.utility, m.scope, m.flat_id, date_trunc('month', r.reading_date), m.unit;


-- -----------------------------------------------------------------------------
-- updated_at triggers and isolation
-- -----------------------------------------------------------------------------
DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['assets', 'maintenance_schedules', 'meters'] LOOP
        EXECUTE format(
            'CREATE TRIGGER %I BEFORE UPDATE ON app.%I
                 FOR EACH ROW EXECUTE FUNCTION app.set_updated_at()',
            t || '_updated_at', t);
    END LOOP;
END;
$$;

SELECT enable_society_isolation(t::regclass)
  FROM unnest(ARRAY['assets', 'maintenance_schedules', 'maintenance_logs', 'meters',
                    'meter_readings', 'utility_tariffs']) AS t;

SELECT check_society_isolation();
INSERT INTO schema_migrations (version, name) VALUES (9, 'facility_utility');

COMMIT;
