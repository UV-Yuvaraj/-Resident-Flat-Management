-- =============================================================================
-- SMART GATE — Migration 11: High-Scale Single-Database & Real-Time Analytics
-- Design: docs/ARCHITECTURE.md
--
-- Implements the single-database scale and analytics upgrades:
--   1. society_live_counters  — 1-row-per-society pre-aggregated dashboard (O(1) read)
--   2. outbox_events          — transactional outbox for async workers & cache eviction
--   3. hourly_metrics         — intraday trend rollups (5–15 min cadence)
--   4. mv_platform_daily_metrics — concurrent-refreshable Super Admin summary
--
-- Follows the apartment-table conventions in migration 1.
-- =============================================================================

BEGIN;
SET LOCAL search_path TO app;


-- -----------------------------------------------------------------------------
-- 1. Live dashboard counters (replaces 16 live COUNT/SUM scans per dashboard open)
--    Updated incrementally via batched outbox deltas and reconciled periodically.
-- -----------------------------------------------------------------------------
CREATE TABLE society_live_counters (
    society_id               uuid PRIMARY KEY DEFAULT current_society_id() REFERENCES societies (id),
    counters_date            date NOT NULL DEFAULT current_date,
    flats_total              integer NOT NULL DEFAULT 0 CHECK (flats_total >= 0),
    flats_vacant             integer NOT NULL DEFAULT 0 CHECK (flats_vacant >= 0),
    flats_rented             integer NOT NULL DEFAULT 0 CHECK (flats_rented >= 0),
    residents_active         integer NOT NULL DEFAULT 0 CHECK (residents_active >= 0),
    approvals_pending        integer NOT NULL DEFAULT 0 CHECK (approvals_pending >= 0),
    visitors_today           integer NOT NULL DEFAULT 0 CHECK (visitors_today >= 0),
    visitors_inside          integer NOT NULL DEFAULT 0 CHECK (visitors_inside >= 0),
    helpers_inside           integer NOT NULL DEFAULT 0 CHECK (helpers_inside >= 0),
    dues_outstanding         numeric(16,2) NOT NULL DEFAULT 0 CHECK (dues_outstanding >= 0),
    dues_overdue             numeric(16,2) NOT NULL DEFAULT 0 CHECK (dues_overdue >= 0),
    collected_this_month     numeric(16,2) NOT NULL DEFAULT 0 CHECK (collected_this_month >= 0),
    tickets_open             integer NOT NULL DEFAULT 0 CHECK (tickets_open >= 0),
    tickets_overdue          integer NOT NULL DEFAULT 0 CHECK (tickets_overdue >= 0),
    bookings_today           integer NOT NULL DEFAULT 0 CHECK (bookings_today >= 0),
    parking_violations_open  integer NOT NULL DEFAULT 0 CHECK (parking_violations_open >= 0),
    maintenance_overdue      integer NOT NULL DEFAULT 0 CHECK (maintenance_overdue >= 0),
    updated_at               timestamptz NOT NULL DEFAULT now()
);

-- O(1) dashboard view used by web and mobile portals
CREATE VIEW v_dashboard_live WITH (security_invoker = true) AS
SELECT counters_date,
       flats_total, flats_vacant, flats_rented,
       residents_active, approvals_pending,
       visitors_today, visitors_inside, helpers_inside,
       dues_outstanding, dues_overdue, collected_this_month,
       tickets_open, tickets_overdue, bookings_today,
       parking_violations_open, maintenance_overdue,
       updated_at
  FROM society_live_counters;

-- Reconcile / recompute the current apartment's live counters from v_dashboard_today
CREATE FUNCTION refresh_society_live_counters(p_date date DEFAULT current_date) RETURNS void
LANGUAGE plpgsql SET search_path = app AS $$
DECLARE
    d v_dashboard_today%ROWTYPE;
BEGIN
    IF NOT row_security_active('app.flats') THEN
        RAISE EXCEPTION 'run refresh_society_live_counters as smartgate_api with app.society_id set';
    END IF;

    SELECT * INTO d FROM v_dashboard_today;

    INSERT INTO society_live_counters (
        society_id, counters_date,
        flats_total, flats_vacant, flats_rented,
        residents_active, approvals_pending,
        visitors_today, visitors_inside, helpers_inside,
        dues_outstanding, dues_overdue, collected_this_month,
        tickets_open, tickets_overdue, bookings_today,
        parking_violations_open, maintenance_overdue
    ) VALUES (
        current_society_id(), p_date,
        d.flats_total, d.flats_vacant, d.flats_rented,
        d.residents_active, d.approvals_pending,
        d.visitors_today, d.visitors_inside, d.helpers_inside,
        d.dues_outstanding, d.dues_overdue, d.collected_this_month,
        d.tickets_open, d.tickets_overdue, d.bookings_today,
        d.parking_violations_open, d.maintenance_overdue
    )
    ON CONFLICT (society_id) DO UPDATE SET
        counters_date           = EXCLUDED.counters_date,
        flats_total             = EXCLUDED.flats_total,
        flats_vacant            = EXCLUDED.flats_vacant,
        flats_rented            = EXCLUDED.flats_rented,
        residents_active        = EXCLUDED.residents_active,
        approvals_pending       = EXCLUDED.approvals_pending,
        visitors_today          = EXCLUDED.visitors_today,
        visitors_inside         = EXCLUDED.visitors_inside,
        helpers_inside          = EXCLUDED.helpers_inside,
        dues_outstanding        = EXCLUDED.dues_outstanding,
        dues_overdue            = EXCLUDED.dues_overdue,
        collected_this_month    = EXCLUDED.collected_this_month,
        tickets_open            = EXCLUDED.tickets_open,
        tickets_overdue         = EXCLUDED.tickets_overdue,
        bookings_today          = EXCLUDED.bookings_today,
        parking_violations_open = EXCLUDED.parking_violations_open,
        maintenance_overdue     = EXCLUDED.maintenance_overdue,
        updated_at              = now();
END;
$$;

-- Apply batched incremental counter deltas from background workers (avoids row locks on hot paths)
CREATE FUNCTION apply_live_counter_deltas(
    p_visitors_today_delta          integer DEFAULT 0,
    p_visitors_inside_delta         integer DEFAULT 0,
    p_helpers_inside_delta          integer DEFAULT 0,
    p_approvals_pending_delta       integer DEFAULT 0,
    p_dues_outstanding_delta        numeric(16,2) DEFAULT 0,
    p_collected_this_month_delta    numeric(16,2) DEFAULT 0,
    p_tickets_open_delta            integer DEFAULT 0,
    p_bookings_today_delta          integer DEFAULT 0,
    p_parking_violations_delta      integer DEFAULT 0
) RETURNS void
LANGUAGE plpgsql SET search_path = app AS $$
BEGIN
    IF NOT row_security_active('app.society_live_counters') THEN
        RAISE EXCEPTION 'run apply_live_counter_deltas as smartgate_api with app.society_id set';
    END IF;

    UPDATE society_live_counters
       SET visitors_today          = GREATEST(0, visitors_today + p_visitors_today_delta),
           visitors_inside         = GREATEST(0, visitors_inside + p_visitors_inside_delta),
           helpers_inside          = GREATEST(0, helpers_inside + p_helpers_inside_delta),
           approvals_pending       = GREATEST(0, approvals_pending + p_approvals_pending_delta),
           dues_outstanding        = GREATEST(0, dues_outstanding + p_dues_outstanding_delta),
           collected_this_month    = GREATEST(0, collected_this_month + p_collected_this_month_delta),
           tickets_open            = GREATEST(0, tickets_open + p_tickets_open_delta),
           bookings_today          = GREATEST(0, bookings_today + p_bookings_today_delta),
           parking_violations_open = GREATEST(0, parking_violations_open + p_parking_violations_delta),
           updated_at              = now()
     WHERE society_id = current_society_id();
END;
$$;


-- -----------------------------------------------------------------------------
-- 2. Transactional Outbox (partitioned monthly)
--    Business transactions append events here atomically; workers dispatch push/SMS,
--    invalidate Redis caches, and batch-update society_live_counters.
-- -----------------------------------------------------------------------------
CREATE TABLE outbox_events (
    id              bigint GENERATED ALWAYS AS IDENTITY,
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    event_type      varchar(80) NOT NULL CHECK (event_type ~ '^[a-z][a-z0-9_.]{1,79}$'),
    aggregate_type  varchar(50) NOT NULL,
    aggregate_id    uuid NOT NULL,
    payload         jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(payload) = 'object'),
    idempotency_key varchar(120),
    status          text NOT NULL DEFAULT 'pending'
                    CHECK (status IN ('pending', 'processing', 'dispatched', 'failed')),
    attempts        smallint NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND 20),
    available_at    timestamptz NOT NULL DEFAULT now(),
    dispatched_at   timestamptz,
    last_error      text,
    created_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (id, created_at)
) PARTITION BY RANGE (created_at);

CREATE INDEX outbox_events_pending_idx ON outbox_events (available_at, id)
    WHERE status IN ('pending', 'failed');
CREATE UNIQUE INDEX outbox_events_dedup_uq ON outbox_events (society_id, idempotency_key, created_at)
    WHERE idempotency_key IS NOT NULL;
CREATE INDEX outbox_events_brin_idx ON outbox_events USING brin (created_at);
SELECT ensure_monthly_partitions('outbox_events', 1, 3);


-- -----------------------------------------------------------------------------
-- 3. Hourly intraday metrics (partitioned monthly)
--    Enables real-time intraday trend charts without scanning raw operational tables.
-- -----------------------------------------------------------------------------
CREATE TABLE hourly_metrics (
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    metric_hour     timestamptz NOT NULL,
    metric_code     varchar(60) NOT NULL CHECK (metric_code ~ '^[a-z_]+\.[a-z_]+$'),
    dimension       varchar(80) NOT NULL DEFAULT '',
    value           numeric(16,2) NOT NULL,
    computed_at     timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (society_id, metric_hour, metric_code, dimension)
) PARTITION BY RANGE (metric_hour);

CREATE INDEX hourly_metrics_code_idx ON hourly_metrics (society_id, metric_code, metric_hour DESC);
CREATE INDEX hourly_metrics_brin_idx ON hourly_metrics USING brin (metric_hour);
SELECT ensure_monthly_partitions('hourly_metrics', 1, 3);

CREATE FUNCTION snapshot_hourly_metrics(p_hour timestamptz DEFAULT date_trunc('hour', now()))
RETURNS integer
LANGUAGE plpgsql SET search_path = app AS $$
DECLARE
    v_hour_start timestamptz := date_trunc('hour', p_hour);
    v_hour_end   timestamptz := v_hour_start + interval '1 hour';
    v_rows       integer;
BEGIN
    IF NOT row_security_active('app.flats') THEN
        RAISE EXCEPTION 'run snapshot_hourly_metrics as smartgate_api with app.society_id set';
    END IF;

    INSERT INTO hourly_metrics (society_id, metric_hour, metric_code, value)
    VALUES
        (current_society_id(), v_hour_start, 'visitors.entries',
            (SELECT count(*) FROM visits WHERE entry_at >= v_hour_start AND entry_at < v_hour_end)),
        (current_society_id(), v_hour_start, 'vehicles.movements',
            (SELECT count(*) FROM vehicle_movements WHERE recorded_at >= v_hour_start AND recorded_at < v_hour_end)),
        (current_society_id(), v_hour_start, 'payments.collected',
            (SELECT coalesce(sum(amount), 0) FROM payments
              WHERE status = 'succeeded' AND paid_at >= v_hour_start AND paid_at < v_hour_end)),
        (current_society_id(), v_hour_start, 'tickets.created',
            (SELECT count(*) FROM tickets WHERE created_at >= v_hour_start AND created_at < v_hour_end)),
        (current_society_id(), v_hour_start, 'tickets.resolved',
            (SELECT count(*) FROM tickets WHERE resolved_at >= v_hour_start AND resolved_at < v_hour_end))
    ON CONFLICT (society_id, metric_hour, metric_code, dimension)
    DO UPDATE SET value = EXCLUDED.value, computed_at = now();

    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RETURN v_rows;
END;
$$;


-- -----------------------------------------------------------------------------
-- 4. Super Admin materialized summary (concurrent-refreshable on Read Replicas)
-- -----------------------------------------------------------------------------
CREATE MATERIALIZED VIEW mv_platform_daily_metrics AS
SELECT s.id AS society_id, s.code AS society_code, s.name AS society_name, s.status AS society_status,
       m.metric_date, m.metric_code, m.value, m.computed_at
  FROM daily_metrics m
  JOIN societies s ON s.id = m.society_id
 WHERE m.dimension = '';

CREATE UNIQUE INDEX mv_platform_daily_metrics_uq
    ON mv_platform_daily_metrics (society_id, metric_date, metric_code);
CREATE INDEX mv_platform_daily_metrics_code_idx
    ON mv_platform_daily_metrics (metric_code, metric_date DESC);

REVOKE ALL ON mv_platform_daily_metrics FROM smartgate_api;
GRANT SELECT ON mv_platform_daily_metrics TO smartgate_api;


-- -----------------------------------------------------------------------------
-- 5. New apartment initialization, updated_at trigger & isolation
-- -----------------------------------------------------------------------------
CREATE FUNCTION init_society_scale_analytics(p_society uuid) RETURNS void
LANGUAGE sql SET search_path = app AS $$
    INSERT INTO society_live_counters (society_id)
    VALUES (p_society)
    ON CONFLICT (society_id) DO NOTHING;
$$;
REVOKE ALL ON FUNCTION init_society_scale_analytics(uuid) FROM PUBLIC;

CREATE TRIGGER societies_init_11_scale
    AFTER INSERT ON societies
    FOR EACH ROW EXECUTE FUNCTION society_init_trigger('init_society_scale_analytics');

SELECT init_society_scale_analytics(id) FROM societies;   -- apartments that already exist

CREATE TRIGGER society_live_counters_updated_at
    BEFORE UPDATE ON society_live_counters
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

SELECT enable_society_isolation(t::regclass)
  FROM unnest(ARRAY['society_live_counters', 'outbox_events', 'hourly_metrics']) AS t;

SELECT check_society_isolation();
INSERT INTO schema_migrations (version, name) VALUES (11, 'scale_and_analytics');

COMMIT;
