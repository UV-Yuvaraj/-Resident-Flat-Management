-- =============================================================================
-- SMART GATE — Migration 4: Maintenance & Helpdesk (module maintenance_helpdesk)
-- Design and user flows: docs/modules/maintenance-helpdesk.md
--
-- Residents raise complaints for their flat or a common area; staff (usually the
-- Facility Manager) assign, work and resolve them; the resident confirms or reopens.
-- Depends on migrations 1 and 3 (next_document_number for ticket numbers).
-- Follows the apartment-table conventions in migration 1.
-- =============================================================================

BEGIN;
SET LOCAL search_path TO app;


CREATE TABLE helpdesk_settings (
    society_id          uuid PRIMARY KEY DEFAULT current_society_id() REFERENCES societies (id),
    ticket_prefix       varchar(10) NOT NULL DEFAULT 'TKT' CHECK (ticket_prefix ~ '^[A-Z0-9]{1,10}$'),
    auto_close_days     smallint NOT NULL DEFAULT 3 CHECK (auto_close_days BETWEEN 1 AND 30),   -- resolved → closed
    reopen_window_days  smallint NOT NULL DEFAULT 7 CHECK (reopen_window_days BETWEEN 0 AND 30),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    updated_by          uuid REFERENCES users (id)
);


-- -----------------------------------------------------------------------------
-- Categories, each with a target resolution time (SLA)
-- -----------------------------------------------------------------------------
CREATE TABLE ticket_categories (
    id                          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id                  uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    name                        varchar(60) NOT NULL,
    description                 text,
    sla_hours                   smallint NOT NULL CHECK (sla_hours BETWEEN 1 AND 720),
    default_assignee_user_id    uuid REFERENCES users (id),
    is_active                   boolean NOT NULL DEFAULT true,
    created_at                  timestamptz NOT NULL DEFAULT now(),
    updated_at                  timestamptz NOT NULL DEFAULT now(),
    created_by                  uuid REFERENCES users (id),
    updated_by                  uuid REFERENCES users (id),
    UNIQUE (society_id, id)
);
CREATE UNIQUE INDEX ticket_categories_name_uq ON ticket_categories (society_id, lower(name));


-- -----------------------------------------------------------------------------
-- Tickets
--   open → assigned → in_progress → resolved → closed
--   on_hold from assigned / in_progress; reopened from resolved (within the window);
--   cancelled by the person who raised it, or an admin
-- -----------------------------------------------------------------------------
CREATE TABLE tickets (
    id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id              uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    ticket_number           varchar(30) NOT NULL,
    category_id             uuid NOT NULL,
    location                text NOT NULL CHECK (location IN ('flat', 'common_area')),
    flat_id                 uuid,
    location_detail         varchar(100),                    -- "Block A lift 2", "kitchen sink"
    raised_by_user_id       uuid NOT NULL REFERENCES users (id),
    raised_by_resident_id   uuid,                            -- NULL when staff raise it
    title                   varchar(120) NOT NULL CHECK (char_length(btrim(title)) >= 3),
    description             text NOT NULL,
    priority                text NOT NULL DEFAULT 'normal' CHECK (priority IN ('low', 'normal', 'high', 'urgent')),
    status                  text NOT NULL DEFAULT 'open' CHECK (status IN
                                ('open', 'assigned', 'in_progress', 'on_hold', 'resolved',
                                 'reopened', 'closed', 'cancelled')),
    assigned_to_user_id     uuid REFERENCES users (id),
    assigned_at             timestamptz,
    due_at                  timestamptz NOT NULL,            -- set from the category SLA
    first_response_at       timestamptz,
    resolved_at             timestamptz,
    closed_at               timestamptz,
    cancelled_reason        text,
    rating                  smallint CHECK (rating BETWEEN 1 AND 5),
    feedback                text,
    created_at              timestamptz NOT NULL DEFAULT now(),
    updated_at              timestamptz NOT NULL DEFAULT now(),
    created_by              uuid REFERENCES users (id),
    updated_by              uuid REFERENCES users (id),
    FOREIGN KEY (society_id, category_id)           REFERENCES ticket_categories (society_id, id),
    FOREIGN KEY (society_id, flat_id)               REFERENCES flats (society_id, id),
    FOREIGN KEY (society_id, raised_by_resident_id) REFERENCES residents (society_id, id),
    UNIQUE (society_id, id),
    UNIQUE (society_id, ticket_number),
    CHECK ((location = 'flat') = (flat_id IS NOT NULL)),
    CHECK (status NOT IN ('assigned', 'in_progress', 'on_hold') OR assigned_to_user_id IS NOT NULL),
    CHECK (status NOT IN ('resolved', 'closed') OR resolved_at IS NOT NULL),
    CHECK (status <> 'closed' OR closed_at IS NOT NULL),
    CHECK (status <> 'cancelled' OR cancelled_reason IS NOT NULL),
    CHECK (rating IS NULL OR status IN ('resolved', 'closed'))
);
CREATE INDEX tickets_queue_idx    ON tickets (society_id, due_at)
    WHERE status IN ('open', 'assigned', 'in_progress', 'on_hold', 'reopened');
CREATE INDEX tickets_assignee_idx ON tickets (society_id, assigned_to_user_id, status);
CREATE INDEX tickets_flat_idx     ON tickets (flat_id, created_at DESC);
CREATE INDEX tickets_raiser_idx   ON tickets (society_id, raised_by_user_id, created_at DESC);

-- Ticket number, SLA due time and status timestamps
CREATE FUNCTION tickets_before() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.ticket_number IS NULL THEN
            NEW.ticket_number := next_document_number(
                NEW.society_id, 'ticket',
                (SELECT ticket_prefix FROM helpdesk_settings WHERE society_id = NEW.society_id),
                current_date);
        END IF;
        IF NEW.due_at IS NULL THEN
            NEW.due_at := now() + make_interval(hours => (SELECT sla_hours FROM ticket_categories
                                                            WHERE id = NEW.category_id));
        END IF;
        IF NEW.assigned_to_user_id IS NULL THEN
            NEW.assigned_to_user_id := (SELECT default_assignee_user_id FROM ticket_categories
                                         WHERE id = NEW.category_id);
            IF NEW.assigned_to_user_id IS NOT NULL THEN
                NEW.status := 'assigned';
            END IF;
        END IF;
    END IF;

    IF NEW.assigned_to_user_id IS NOT NULL
       AND (TG_OP = 'INSERT' OR NEW.assigned_to_user_id IS DISTINCT FROM OLD.assigned_to_user_id) THEN
        NEW.assigned_at := now();
    END IF;
    IF NEW.status = 'resolved' AND (TG_OP = 'INSERT' OR OLD.status <> 'resolved') THEN
        NEW.resolved_at := now();
    END IF;
    IF NEW.status = 'closed' AND (TG_OP = 'INSERT' OR OLD.status <> 'closed') THEN
        NEW.closed_at := now();
    END IF;
    IF NEW.status = 'reopened' AND TG_OP = 'UPDATE' AND OLD.status <> 'reopened' THEN
        NEW.resolved_at := NULL;
        NEW.rating := NULL;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER tickets_before
    BEFORE INSERT OR UPDATE ON tickets
    FOR EACH ROW EXECUTE FUNCTION tickets_before();

-- Timeline shown on the ticket (every status change and reassignment)
CREATE TABLE ticket_events (
    id              bigint GENERATED ALWAYS AS IDENTITY,
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    ticket_id       uuid NOT NULL,
    from_status     text,
    to_status       text NOT NULL,
    assigned_to     uuid REFERENCES users (id),
    actor_user_id   uuid REFERENCES users (id),
    created_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (id, created_at),
    FOREIGN KEY (society_id, ticket_id) REFERENCES tickets (society_id, id)
) PARTITION BY RANGE (created_at);
CREATE INDEX ticket_events_ticket_idx ON ticket_events (ticket_id, created_at);
CREATE INDEX ticket_events_brin_idx   ON ticket_events USING brin (created_at);
SELECT ensure_monthly_partitions('ticket_events', 1, 3);

CREATE FUNCTION tickets_after() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
BEGIN
    IF TG_OP = 'INSERT'
       OR NEW.status IS DISTINCT FROM OLD.status
       OR NEW.assigned_to_user_id IS DISTINCT FROM OLD.assigned_to_user_id THEN
        INSERT INTO ticket_events (society_id, ticket_id, from_status, to_status, assigned_to, actor_user_id)
        VALUES (NEW.society_id, NEW.id,
                CASE WHEN TG_OP = 'UPDATE' THEN OLD.status END,
                NEW.status, NEW.assigned_to_user_id,
                coalesce(NEW.updated_by, NEW.created_by));
    END IF;
    RETURN NULL;
END;
$$;
CREATE TRIGGER tickets_after
    AFTER INSERT OR UPDATE ON tickets
    FOR EACH ROW EXECUTE FUNCTION tickets_after();


-- -----------------------------------------------------------------------------
-- Conversation and attachments
-- -----------------------------------------------------------------------------
CREATE TABLE ticket_comments (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    ticket_id       uuid NOT NULL,
    author_user_id  uuid NOT NULL REFERENCES users (id),
    body            text NOT NULL CHECK (char_length(btrim(body)) >= 1),
    is_internal     boolean NOT NULL DEFAULT false,     -- staff-only note; residents never see it
    created_at      timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY (society_id, ticket_id) REFERENCES tickets (society_id, id),
    UNIQUE (society_id, id)
);
CREATE INDEX ticket_comments_ticket_idx ON ticket_comments (ticket_id, created_at);

CREATE TABLE ticket_attachments (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    ticket_id       uuid NOT NULL,
    comment_id      uuid,
    file_url        text NOT NULL,
    content_type    varchar(100) NOT NULL
                    CHECK (content_type IN ('image/jpeg', 'image/png', 'image/webp', 'application/pdf', 'video/mp4')),
    size_bytes      integer NOT NULL CHECK (size_bytes BETWEEN 1 AND 10485760),     -- 10 MB
    uploaded_by     uuid NOT NULL REFERENCES users (id),
    created_at      timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY (society_id, ticket_id)  REFERENCES tickets (society_id, id),
    FOREIGN KEY (society_id, comment_id) REFERENCES ticket_comments (society_id, id)
);
CREATE INDEX ticket_attachments_ticket_idx ON ticket_attachments (ticket_id);


-- -----------------------------------------------------------------------------
-- Views
-- -----------------------------------------------------------------------------
CREATE VIEW v_ticket_queue WITH (security_invoker = true) AS
SELECT t.id AS ticket_id, t.ticket_number, t.title, t.priority, t.status, t.due_at,
       t.due_at < now() AS is_overdue,
       c.name AS category, t.location, b.name AS block_name, f.flat_number,
       t.assigned_to_user_id, t.created_at
  FROM tickets t
  JOIN ticket_categories c ON c.id = t.category_id
  LEFT JOIN flats  f ON f.id = t.flat_id
  LEFT JOIN blocks b ON b.id = f.block_id
 WHERE t.status IN ('open', 'assigned', 'in_progress', 'on_hold', 'reopened');


-- -----------------------------------------------------------------------------
-- New apartments get helpdesk settings and the starting categories
-- -----------------------------------------------------------------------------
CREATE FUNCTION init_society_maintenance_helpdesk(p_society uuid) RETURNS void
LANGUAGE sql SET search_path = app AS $$
    INSERT INTO helpdesk_settings (society_id) VALUES (p_society);
    INSERT INTO ticket_categories (society_id, name, sla_hours) VALUES
        (p_society, 'Plumbing', 48), (p_society, 'Electrical', 24), (p_society, 'Lift', 4),
        (p_society, 'Housekeeping', 24), (p_society, 'Security', 4),
        (p_society, 'Common area', 72), (p_society, 'Other', 72);
$$;
REVOKE ALL ON FUNCTION init_society_maintenance_helpdesk(uuid) FROM PUBLIC;

CREATE TRIGGER societies_init_04_maintenance_helpdesk
    AFTER INSERT ON societies
    FOR EACH ROW EXECUTE FUNCTION society_init_trigger('init_society_maintenance_helpdesk');

SELECT init_society_maintenance_helpdesk(id) FROM societies;   -- apartments that already exist


-- -----------------------------------------------------------------------------
-- updated_at triggers and isolation
-- -----------------------------------------------------------------------------
DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['helpdesk_settings', 'ticket_categories', 'tickets'] LOOP
        EXECUTE format(
            'CREATE TRIGGER %I BEFORE UPDATE ON app.%I
                 FOR EACH ROW EXECUTE FUNCTION app.set_updated_at()',
            t || '_updated_at', t);
    END LOOP;
END;
$$;

SELECT enable_society_isolation(t::regclass)
  FROM unnest(ARRAY['helpdesk_settings', 'ticket_categories', 'tickets', 'ticket_events',
                    'ticket_comments', 'ticket_attachments']) AS t;

SELECT check_society_isolation();
INSERT INTO schema_migrations (version, name) VALUES (4, 'maintenance_helpdesk');

COMMIT;
