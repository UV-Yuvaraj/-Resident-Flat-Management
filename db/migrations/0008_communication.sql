-- =============================================================================
-- SMART GATE — Migration 8: Communication (module communication)
-- Design: docs/modules/communication.md
--
-- Notices to everyone or to chosen blocks, flats or roles; polls; society documents;
-- and the notification centre every module writes to (push, SMS, email, in-app).
-- Follows the apartment-table conventions in migration 1.
-- =============================================================================

BEGIN;
SET LOCAL search_path TO app;


-- -----------------------------------------------------------------------------
-- Notices
-- -----------------------------------------------------------------------------
CREATE TABLE notices (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id          uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    title               varchar(150) NOT NULL CHECK (char_length(btrim(title)) >= 3),
    body                text NOT NULL,
    category            text NOT NULL DEFAULT 'general' CHECK (category IN
                            ('general', 'maintenance', 'event', 'meeting', 'emergency', 'finance', 'security')),
    audience            text NOT NULL DEFAULT 'everyone' CHECK (audience IN ('everyone', 'selected')),
    attachment_url      text,
    is_pinned           boolean NOT NULL DEFAULT false,
    requires_ack        boolean NOT NULL DEFAULT false,       -- residents tap "I have read this"
    send_push           boolean NOT NULL DEFAULT true,
    send_sms            boolean NOT NULL DEFAULT false,       -- emergencies; costs money
    status              text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'scheduled', 'published', 'archived')),
    publish_at          timestamptz,
    published_at        timestamptz,
    expires_at          timestamptz,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    created_by          uuid REFERENCES users (id),
    updated_by          uuid REFERENCES users (id),
    UNIQUE (society_id, id),
    CHECK (status <> 'scheduled' OR publish_at IS NOT NULL),
    CHECK (status <> 'published' OR published_at IS NOT NULL),
    CHECK (expires_at IS NULL OR expires_at > coalesce(published_at, publish_at, created_at))
);
CREATE INDEX notices_live_idx ON notices (society_id, published_at DESC) WHERE status = 'published';

-- When audience = 'selected': each row adds a block, a flat, or a role (e.g. all owners)
CREATE TABLE notice_audiences (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    notice_id       uuid NOT NULL,
    block_id        uuid,
    flat_id         uuid,
    role_code       varchar(40),             -- owner, tenant, family, guard, accountant …
    FOREIGN KEY (society_id, notice_id) REFERENCES notices (society_id, id),
    FOREIGN KEY (society_id, block_id)  REFERENCES blocks (society_id, id),
    FOREIGN KEY (society_id, flat_id)   REFERENCES flats (society_id, id),
    CHECK (num_nonnulls(block_id, flat_id, role_code) = 1)
);
CREATE INDEX notice_audiences_notice_idx ON notice_audiences (notice_id);

CREATE TABLE notice_reads (
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    notice_id       uuid NOT NULL,
    user_id         uuid NOT NULL REFERENCES users (id),
    read_at         timestamptz NOT NULL DEFAULT now(),
    acknowledged_at timestamptz,
    PRIMARY KEY (notice_id, user_id),
    FOREIGN KEY (society_id, notice_id) REFERENCES notices (society_id, id)
);


-- -----------------------------------------------------------------------------
-- Polls (one vote per flat, or one per resident)
-- -----------------------------------------------------------------------------
CREATE TABLE polls (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id          uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    title               varchar(150) NOT NULL,
    description         text,
    vote_per            text NOT NULL DEFAULT 'flat' CHECK (vote_per IN ('flat', 'resident')),
    voters              text NOT NULL DEFAULT 'owners' CHECK (voters IN ('owners', 'owners_and_tenants', 'all_residents')),
    is_anonymous        boolean NOT NULL DEFAULT false,
    allow_multiple      boolean NOT NULL DEFAULT false,      -- tick more than one option
    results_visible     text NOT NULL DEFAULT 'after_close' CHECK (results_visible IN ('always', 'after_close', 'admins_only')),
    starts_at           timestamptz NOT NULL,
    ends_at             timestamptz NOT NULL,
    status              text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'open', 'closed', 'cancelled')),
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    created_by          uuid REFERENCES users (id),
    updated_by          uuid REFERENCES users (id),
    UNIQUE (society_id, id),
    CHECK (ends_at > starts_at)
);

CREATE TABLE poll_options (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    poll_id         uuid NOT NULL,
    label           varchar(150) NOT NULL,
    sort_order      smallint NOT NULL DEFAULT 0,
    FOREIGN KEY (society_id, poll_id) REFERENCES polls (society_id, id),
    UNIQUE (poll_id, sort_order),
    UNIQUE (poll_id, id)
);

CREATE TABLE poll_votes (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    poll_id         uuid NOT NULL,
    option_id       uuid NOT NULL,
    flat_id         uuid NOT NULL,
    resident_id     uuid NOT NULL,
    voter_key       uuid NOT NULL,          -- flat_id or resident_id, depending on the poll (set by trigger)
    single_choice   boolean NOT NULL,       -- copied from the poll by the trigger
    voted_at        timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY (society_id, poll_id)     REFERENCES polls (society_id, id),
    FOREIGN KEY (poll_id, option_id)      REFERENCES poll_options (poll_id, id),   -- option belongs to this poll
    FOREIGN KEY (society_id, flat_id)     REFERENCES flats (society_id, id),
    FOREIGN KEY (society_id, resident_id) REFERENCES residents (society_id, id),
    UNIQUE (poll_id, voter_key, option_id)
);
-- Single-choice polls: one vote per flat or resident, even if two family members tap at once
CREATE UNIQUE INDEX poll_votes_single_uq ON poll_votes (poll_id, voter_key) WHERE single_choice;
CREATE INDEX poll_votes_poll_idx ON poll_votes (poll_id, option_id);

-- One vote per flat or per resident (or one per option when several are allowed),
-- only while the poll is open, only by eligible voters
CREATE FUNCTION poll_votes_check() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
DECLARE
    p       polls%ROWTYPE;
    v_role  text;
BEGIN
    SELECT * INTO p FROM polls WHERE id = NEW.poll_id;
    IF p.status <> 'open' OR now() NOT BETWEEN p.starts_at AND p.ends_at THEN
        RAISE EXCEPTION 'this poll is not open for voting';
    END IF;
    SELECT fr.role INTO v_role FROM flat_residents fr
     WHERE fr.flat_id = NEW.flat_id AND fr.resident_id = NEW.resident_id AND fr.status = 'active';
    IF v_role IS NULL
       OR (p.voters = 'owners' AND v_role <> 'owner')
       OR (p.voters = 'owners_and_tenants' AND v_role NOT IN ('owner', 'tenant')) THEN
        RAISE EXCEPTION 'you are not eligible to vote in this poll for this flat';
    END IF;
    NEW.voter_key := CASE p.vote_per WHEN 'flat' THEN NEW.flat_id ELSE NEW.resident_id END;
    NEW.single_choice := NOT p.allow_multiple;
    RETURN NEW;                 -- duplicates are refused by poll_votes_single_uq
END;
$$;
CREATE TRIGGER poll_votes_check
    BEFORE INSERT ON poll_votes
    FOR EACH ROW EXECUTE FUNCTION poll_votes_check();

CREATE VIEW v_poll_results WITH (security_invoker = true) AS
SELECT o.poll_id, o.id AS option_id, o.label, o.sort_order, count(v.id) AS votes
  FROM poll_options o
  LEFT JOIN poll_votes v ON v.option_id = o.id
 GROUP BY o.poll_id, o.id, o.label, o.sort_order;


-- -----------------------------------------------------------------------------
-- Society documents (bye-laws, AGM minutes, circulars …)
-- -----------------------------------------------------------------------------
CREATE TABLE society_documents (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    title           varchar(150) NOT NULL,
    category        text NOT NULL DEFAULT 'other' CHECK (category IN
                        ('byelaws', 'minutes', 'circular', 'financial', 'legal', 'form', 'other')),
    file_url        text NOT NULL,
    visibility      text NOT NULL DEFAULT 'residents' CHECK (visibility IN ('residents', 'owners', 'staff')),
    is_active       boolean NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    updated_by      uuid REFERENCES users (id)
);


-- -----------------------------------------------------------------------------
-- Notification centre: every module writes here; a worker sends push / SMS / email
-- and the app reads the in-app list. Used in every apartment, whichever modules are on.
-- -----------------------------------------------------------------------------
CREATE TABLE notifications (
    id              bigint GENERATED ALWAYS AS IDENTITY,
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    user_id         uuid NOT NULL REFERENCES users (id),
    channel         text NOT NULL CHECK (channel IN ('push', 'sms', 'email', 'in_app')),
    module_code     varchar(40) NOT NULL,               -- which module sent it
    template        varchar(60) NOT NULL,               -- 'visitor_waiting', 'bill_issued' …
    title           varchar(150) NOT NULL,
    body            text NOT NULL,
    data            jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(data) = 'object'),   -- deep-link target
    entity          varchar(50),
    entity_id       uuid,
    priority        text NOT NULL DEFAULT 'normal' CHECK (priority IN ('normal', 'high')),
    status          text NOT NULL DEFAULT 'queued' CHECK (status IN ('queued', 'sent', 'delivered', 'failed', 'read')),
    attempts        smallint NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND 10),
    error           text,
    sent_at         timestamptz,
    read_at         timestamptz,
    created_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (id, created_at),
    CHECK (status <> 'failed' OR error IS NOT NULL),
    CHECK (status <> 'read' OR read_at IS NOT NULL)
) PARTITION BY RANGE (created_at);
CREATE INDEX notifications_queue_idx  ON notifications (society_id, priority DESC, created_at) WHERE status = 'queued';
CREATE INDEX notifications_user_idx   ON notifications (society_id, user_id, created_at DESC);
CREATE INDEX notifications_unread_idx ON notifications (society_id, user_id) WHERE channel = 'in_app' AND status <> 'read';
CREATE INDEX notifications_brin_idx   ON notifications USING brin (created_at);
SELECT ensure_monthly_partitions('notifications', 1, 3);

-- Per-person choices in this apartment: which kinds of messages they want, on which channel
CREATE TABLE notification_preferences (
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    user_id         uuid NOT NULL REFERENCES users (id),
    template        varchar(60) NOT NULL,
    channel         text NOT NULL CHECK (channel IN ('push', 'sms', 'email')),
    is_enabled      boolean NOT NULL DEFAULT true,
    updated_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (society_id, user_id, template, channel)
);


-- -----------------------------------------------------------------------------
-- updated_at triggers and isolation
-- -----------------------------------------------------------------------------
DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['notices', 'polls', 'society_documents', 'notification_preferences'] LOOP
        EXECUTE format(
            'CREATE TRIGGER %I BEFORE UPDATE ON app.%I
                 FOR EACH ROW EXECUTE FUNCTION app.set_updated_at()',
            t || '_updated_at', t);
    END LOOP;
END;
$$;

SELECT enable_society_isolation(t::regclass)
  FROM unnest(ARRAY['notices', 'notice_audiences', 'notice_reads', 'polls', 'poll_options',
                    'poll_votes', 'society_documents', 'notifications', 'notification_preferences']) AS t;

SELECT check_society_isolation();
INSERT INTO schema_migrations (version, name) VALUES (8, 'communication');

COMMIT;
