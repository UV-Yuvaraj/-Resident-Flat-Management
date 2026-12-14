-- =============================================================================
-- SMART GATE — Migration 10: Reports & Analytics (module reports_analytics)
-- Design: docs/modules/reports-analytics.md
--
-- Live numbers come from views over the other modules. A nightly job also stores
-- daily snapshots (for trend charts); the super admin dashboard reads them across
-- apartments through v_platform_daily_metrics.
-- Scheduled reports are generated as files and emailed or shown in the app.
-- Reads tables from migrations 1 – 9. Follows the apartment-table conventions in migration 1.
-- =============================================================================

BEGIN;
SET LOCAL search_path TO app;


-- One number per metric per day, e.g. ('2026-11-15', 'flats.rented', 112).
-- dimension narrows it ('block:A', 'category:Plumbing'); '' means the whole apartment.
CREATE TABLE daily_metrics (
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    metric_date     date NOT NULL,
    metric_code     varchar(60) NOT NULL CHECK (metric_code ~ '^[a-z_]+\.[a-z_]+$'),
    dimension       varchar(80) NOT NULL DEFAULT '',
    value           numeric(16,2) NOT NULL,
    computed_at     timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (society_id, metric_date, metric_code, dimension)
);
CREATE INDEX daily_metrics_code_idx ON daily_metrics (society_id, metric_code, metric_date DESC);
-- Super admin dashboard: one metric across every apartment
CREATE INDEX daily_metrics_platform_idx ON daily_metrics (metric_code, metric_date DESC) WHERE dimension = '';

-- Reports people asked to receive regularly
CREATE TABLE report_schedules (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id          uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    report_code         varchar(60) NOT NULL,       -- 'occupancy_summary', 'dues_ageing', 'visitor_log' …
    title               varchar(150) NOT NULL,
    parameters          jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(parameters) = 'object'),
    format              text NOT NULL DEFAULT 'xlsx' CHECK (format IN ('xlsx', 'pdf', 'csv')),
    frequency           text NOT NULL CHECK (frequency IN ('daily', 'weekly', 'monthly')),
    recipient_user_ids  uuid[] NOT NULL CHECK (cardinality(recipient_user_ids) BETWEEN 1 AND 50),
    next_run_at         timestamptz NOT NULL,
    is_active           boolean NOT NULL DEFAULT true,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    created_by          uuid REFERENCES users (id),
    updated_by          uuid REFERENCES users (id),
    UNIQUE (society_id, id)
);
CREATE INDEX report_schedules_due_idx ON report_schedules (society_id, next_run_at) WHERE is_active;

-- Every generated report file, scheduled or on demand
CREATE TABLE report_runs (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id          uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    schedule_id         uuid,
    report_code         varchar(60) NOT NULL,
    parameters          jsonb NOT NULL DEFAULT '{}',
    format              text NOT NULL CHECK (format IN ('xlsx', 'pdf', 'csv')),
    status              text NOT NULL DEFAULT 'queued' CHECK (status IN ('queued', 'running', 'succeeded', 'failed')),
    file_url            text,
    row_count           integer CHECK (row_count >= 0),
    error               text,
    requested_by        uuid REFERENCES users (id),
    started_at          timestamptz,
    finished_at         timestamptz,
    created_at          timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY (society_id, schedule_id) REFERENCES report_schedules (society_id, id),
    CHECK (status <> 'succeeded' OR file_url IS NOT NULL),
    CHECK (status <> 'failed' OR error IS NOT NULL),
    CHECK (finished_at IS NULL OR started_at IS NULL OR finished_at >= started_at)
);
CREATE INDEX report_runs_queue_idx ON report_runs (society_id, created_at) WHERE status = 'queued';
CREATE INDEX report_runs_user_idx  ON report_runs (society_id, requested_by, created_at DESC);


-- -----------------------------------------------------------------------------
-- Today's dashboard: one row of headline numbers across modules, for the apartment
-- the transaction works in (row-level security does the filtering).
-- Each figure reads only its own module's tables, so a module that is switched off
-- simply shows zero (its tables have no rows for this apartment).
-- -----------------------------------------------------------------------------
CREATE VIEW v_dashboard_today WITH (security_invoker = true) AS
SELECT
    (SELECT count(*) FROM flats WHERE is_active)                                         AS flats_total,
    (SELECT count(*) FROM flats WHERE is_active AND occupancy_status = 'vacant')         AS flats_vacant,
    (SELECT count(*) FROM flats WHERE is_active AND occupancy_status = 'rented')         AS flats_rented,
    (SELECT count(*) FROM residents WHERE status = 'active')                             AS residents_active,
    (SELECT count(*) FROM resident_requests WHERE status = 'pending')                    AS approvals_pending,
    (SELECT count(*) FROM visits WHERE created_at >= current_date)                       AS visitors_today,
    (SELECT count(*) FROM visits WHERE status = 'inside')                                AS visitors_inside,
    (SELECT count(*) FROM helper_attendance WHERE exit_at IS NULL)                       AS helpers_inside,
    (SELECT coalesce(sum(total_amount - amount_paid), 0) FROM bills
      WHERE status IN ('issued', 'partially_paid'))                                      AS dues_outstanding,
    (SELECT coalesce(sum(total_amount - amount_paid), 0) FROM bills
      WHERE status IN ('issued', 'partially_paid') AND due_date < current_date)          AS dues_overdue,
    (SELECT coalesce(sum(amount), 0) FROM payments
      WHERE status = 'succeeded' AND paid_at >= date_trunc('month', now()))              AS collected_this_month,
    (SELECT count(*) FROM tickets
      WHERE status IN ('open', 'assigned', 'in_progress', 'on_hold', 'reopened'))        AS tickets_open,
    (SELECT count(*) FROM tickets
      WHERE status IN ('open', 'assigned', 'in_progress', 'on_hold', 'reopened')
        AND due_at < now())                                                              AS tickets_overdue,
    (SELECT count(*) FROM amenity_bookings
      WHERE status = 'confirmed' AND starts_at::date = current_date)                     AS bookings_today,
    (SELECT count(*) FROM parking_violations WHERE status = 'open')                      AS parking_violations_open,
    (SELECT count(*) FROM maintenance_schedules
      WHERE is_active AND next_due_on < current_date)                                    AS maintenance_overdue;


-- -----------------------------------------------------------------------------
-- Nightly snapshot: write today's headline numbers into daily_metrics for the
-- apartment the transaction works in. The job runs it once per active apartment,
-- as smartgate_api with app.society_id set. Safe to run more than once a day (it
-- replaces that day's values).
-- -----------------------------------------------------------------------------
CREATE FUNCTION snapshot_daily_metrics(p_date date DEFAULT current_date) RETURNS integer
LANGUAGE plpgsql SET search_path = app AS $$
DECLARE
    d       v_dashboard_today%ROWTYPE;
    v_rows  integer;
BEGIN
    -- As the owner, row-level security is off and the dashboard would add up every apartment
    IF NOT row_security_active('app.flats') THEN
        RAISE EXCEPTION 'run snapshot_daily_metrics as smartgate_api with app.society_id set';
    END IF;

    SELECT * INTO d FROM v_dashboard_today;
    INSERT INTO daily_metrics (society_id, metric_date, metric_code, value)
    VALUES (current_society_id(), p_date, 'flats.total',             d.flats_total),
           (current_society_id(), p_date, 'flats.vacant',            d.flats_vacant),
           (current_society_id(), p_date, 'flats.rented',            d.flats_rented),
           (current_society_id(), p_date, 'residents.active',        d.residents_active),
           (current_society_id(), p_date, 'visitors.daily',          d.visitors_today),
           (current_society_id(), p_date, 'dues.outstanding',        d.dues_outstanding),
           (current_society_id(), p_date, 'dues.overdue',            d.dues_overdue),
           (current_society_id(), p_date, 'payments.month_to_date',  d.collected_this_month),
           (current_society_id(), p_date, 'tickets.open',            d.tickets_open),
           (current_society_id(), p_date, 'tickets.overdue',         d.tickets_overdue)
    ON CONFLICT (society_id, metric_date, metric_code, dimension)
    DO UPDATE SET value = EXCLUDED.value, computed_at = now();
    GET DIAGNOSTICS v_rows = ROW_COUNT;

    -- Occupancy by block, for the per-block trend chart
    INSERT INTO daily_metrics (society_id, metric_date, metric_code, dimension, value)
    SELECT current_society_id(), p_date, 'flats.occupied', 'block:' || block_name, owner_occupied + rented
      FROM v_occupancy_summary
    ON CONFLICT (society_id, metric_date, metric_code, dimension)
    DO UPDATE SET value = EXCLUDED.value, computed_at = now();

    RETURN v_rows;
END;
$$;


-- -----------------------------------------------------------------------------
-- Super admin dashboard: headline numbers of every apartment.
-- Deliberately NOT security_invoker: it runs as the owner and reads across apartments,
-- so it is read-only and the API uses it only for super admin screens (DB.md §3).
-- -----------------------------------------------------------------------------
CREATE VIEW v_platform_daily_metrics AS
SELECT s.id AS society_id, s.code AS society_code, s.name AS society_name, s.status AS society_status,
       m.metric_date, m.metric_code, m.value, m.computed_at
  FROM daily_metrics m
  JOIN societies s ON s.id = m.society_id
 WHERE m.dimension = '';

REVOKE ALL ON v_platform_daily_metrics FROM smartgate_api;
GRANT SELECT ON v_platform_daily_metrics TO smartgate_api;


-- -----------------------------------------------------------------------------
-- updated_at triggers and isolation
-- -----------------------------------------------------------------------------
DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['report_schedules'] LOOP
        EXECUTE format(
            'CREATE TRIGGER %I BEFORE UPDATE ON app.%I
                 FOR EACH ROW EXECUTE FUNCTION app.set_updated_at()',
            t || '_updated_at', t);
    END LOOP;
END;
$$;

SELECT enable_society_isolation(t::regclass)
  FROM unnest(ARRAY['daily_metrics', 'report_schedules', 'report_runs']) AS t;

SELECT check_society_isolation();
INSERT INTO schema_migrations (version, name) VALUES (10, 'reports_analytics');

COMMIT;
