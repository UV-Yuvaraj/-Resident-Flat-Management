-- =============================================================================
-- SMART GATE — Tenant migration 10: Reports & Analytics (module reports_analytics)
-- Design: docs/modules/reports-analytics.md
--
-- Live numbers come from views over the other modules. A nightly job also stores
-- daily snapshots (for trend charts) and copies a few of them to
-- platform.society_daily_metrics for the super admin dashboard.
-- Scheduled reports are generated as files and emailed or shown in the app.
-- Run with search_path set to the apartment schema. Reads tables from migrations 1 – 9.
-- =============================================================================

DO $$
BEGIN
    IF current_schema() IS NULL OR current_schema() !~ '^apt_[a-z0-9_]{3,40}$' THEN
        RAISE EXCEPTION 'search_path must start with the apartment schema (apt_...); current schema is %',
            coalesce(current_schema(), '(none)');
    END IF;
END;
$$;


-- One number per metric per day, e.g. ('2026-11-15', 'flats.rented', 112).
-- dimension narrows it ('block:A', 'category:Plumbing'); '' means the whole apartment.
CREATE TABLE daily_metrics (
    metric_date     date NOT NULL,
    metric_code     varchar(60) NOT NULL CHECK (metric_code ~ '^[a-z_]+\.[a-z_]+$'),
    dimension       varchar(80) NOT NULL DEFAULT '',
    value           numeric(16,2) NOT NULL,
    computed_at     timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (metric_date, metric_code, dimension)
);
CREATE INDEX daily_metrics_code_idx ON daily_metrics (metric_code, metric_date DESC);

-- Reports people asked to receive regularly
CREATE TABLE report_schedules (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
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
    created_by          uuid REFERENCES platform.users (id),
    updated_by          uuid REFERENCES platform.users (id)
);
CREATE INDEX report_schedules_due_idx ON report_schedules (next_run_at) WHERE is_active;

-- Every generated report file, scheduled or on demand
CREATE TABLE report_runs (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    schedule_id         uuid REFERENCES report_schedules (id),
    report_code         varchar(60) NOT NULL,
    parameters          jsonb NOT NULL DEFAULT '{}',
    format              text NOT NULL CHECK (format IN ('xlsx', 'pdf', 'csv')),
    status              text NOT NULL DEFAULT 'queued' CHECK (status IN ('queued', 'running', 'succeeded', 'failed')),
    file_url            text,
    row_count           integer CHECK (row_count >= 0),
    error               text,
    requested_by        uuid REFERENCES platform.users (id),
    started_at          timestamptz,
    finished_at         timestamptz,
    created_at          timestamptz NOT NULL DEFAULT now(),
    CHECK (status <> 'succeeded' OR file_url IS NOT NULL),
    CHECK (status <> 'failed' OR error IS NOT NULL),
    CHECK (finished_at IS NULL OR started_at IS NULL OR finished_at >= started_at)
);
CREATE INDEX report_runs_queue_idx ON report_runs (created_at) WHERE status = 'queued';
CREATE INDEX report_runs_user_idx  ON report_runs (requested_by, created_at DESC);


-- -----------------------------------------------------------------------------
-- Today's dashboard: one row of headline numbers across modules.
-- Each figure reads only its own module's tables, so a module that is switched off
-- simply shows zero (its tables exist but are empty).
-- -----------------------------------------------------------------------------
CREATE VIEW v_dashboard_today AS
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
-- Nightly snapshot: write today's headline numbers into daily_metrics.
-- Safe to run more than once a day (it replaces that day's values).
-- -----------------------------------------------------------------------------
CREATE FUNCTION snapshot_daily_metrics(p_date date DEFAULT current_date) RETURNS integer
LANGUAGE plpgsql SET search_path FROM CURRENT AS $$
DECLARE
    d       v_dashboard_today%ROWTYPE;
    v_rows  integer;
BEGIN
    SELECT * INTO d FROM v_dashboard_today;
    INSERT INTO daily_metrics (metric_date, metric_code, value)
    VALUES (p_date, 'flats.total',             d.flats_total),
           (p_date, 'flats.vacant',            d.flats_vacant),
           (p_date, 'flats.rented',            d.flats_rented),
           (p_date, 'residents.active',        d.residents_active),
           (p_date, 'visitors.daily',          d.visitors_today),
           (p_date, 'dues.outstanding',        d.dues_outstanding),
           (p_date, 'dues.overdue',            d.dues_overdue),
           (p_date, 'payments.month_to_date',  d.collected_this_month),
           (p_date, 'tickets.open',            d.tickets_open),
           (p_date, 'tickets.overdue',         d.tickets_overdue)
    ON CONFLICT (metric_date, metric_code, dimension)
    DO UPDATE SET value = EXCLUDED.value, computed_at = now();
    GET DIAGNOSTICS v_rows = ROW_COUNT;

    -- Occupancy by block, for the per-block trend chart
    INSERT INTO daily_metrics (metric_date, metric_code, dimension, value)
    SELECT p_date, 'flats.occupied', 'block:' || block_name, owner_occupied + rented
      FROM v_occupancy_summary
    ON CONFLICT (metric_date, metric_code, dimension)
    DO UPDATE SET value = EXCLUDED.value, computed_at = now();

    RETURN v_rows;
END;
$$;


DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['report_schedules'] LOOP
        EXECUTE format(
            'CREATE TRIGGER %I BEFORE UPDATE ON %I.%I
                 FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at()',
            t || '_updated_at', current_schema(), t);
    END LOOP;
END;
$$;
