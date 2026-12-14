-- =============================================================================
-- SMART GATE — Migration 1: Resident & Flat Management (module resident_flat, core)
-- PostgreSQL 15 or later. Design: docs/modules/resident-flat.md, docs/DB.md
--
-- Conventions for every apartment table (this migration and all later ones)
--   * society_id on every row, defaulting to the apartment the transaction works in
--     (current_society_id()). Row-level security limits every query to that apartment.
--   * Links between apartment tables are composite foreign keys (society_id, x_id), so
--     a row can never point at another apartment's data. Parents expose
--     UNIQUE (society_id, id) for this.
--   * Unique rules (RULE-01, RULE-02 …) are per apartment: unique indexes start with
--     society_id.
--   * Status / type columns are text + CHECK, so values can be added in a migration.
--   * Nothing with history is deleted (RULE-07). The API role has no DELETE privilege
--     on apartment tables; rows are deactivated or marked moved_out.
--   * created_by / updated_by point at users.
-- =============================================================================

BEGIN;
SET LOCAL search_path TO app;


-- =============================================================================
-- 1. Apartment settings (one row per apartment)
--    Defaults reflect the open questions in PRD §16 until the client answers.
-- =============================================================================

CREATE TABLE settings (
    society_id                  uuid PRIMARY KEY DEFAULT current_society_id() REFERENCES societies (id),
    family_auto_approve         boolean NOT NULL DEFAULT true,     -- FR-21, PRD §16 Q1
    default_billing_party       text NOT NULL DEFAULT 'owner'      -- FR-14, PRD §16 Q2
                                CHECK (default_billing_party IN ('owner', 'tenant')),
    tenant_id_proof_required    boolean NOT NULL DEFAULT false,    -- PRD §16 Q3
    sms_invite_on_import        boolean NOT NULL DEFAULT false,    -- FR-31, PRD §16 Q6
    lease_reminder_days         smallint NOT NULL DEFAULT 30       -- FR-43
                                CHECK (lease_reminder_days BETWEEN 1 AND 365),
    updated_at                  timestamptz NOT NULL DEFAULT now(),
    updated_by                  uuid REFERENCES users (id)
);

-- Configurable flat types (FR-05)
CREATE TABLE flat_types (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    name            varchar(50) NOT NULL,           -- 1BHK, 2BHK, Villa, Shop …
    is_active       boolean NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    updated_by      uuid REFERENCES users (id),
    UNIQUE (society_id, id)
);
CREATE UNIQUE INDEX flat_types_name_uq ON flat_types (society_id, lower(name));


-- =============================================================================
-- 2. Structure: blocks → floors → flats   (BR-01, BR-02)
-- =============================================================================

CREATE TABLE blocks (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    name            varchar(50) NOT NULL,
    code            varchar(10),
    floor_count     smallint NOT NULL CHECK (floor_count BETWEEN 0 AND 200),   -- floors above ground
    basement_count  smallint NOT NULL DEFAULT 0 CHECK (basement_count BETWEEN 0 AND 10),
    description     text,
    is_active       boolean NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    updated_by      uuid REFERENCES users (id),
    UNIQUE (society_id, id)
);
-- RULE-01: block name unique within the apartment
CREATE UNIQUE INDEX blocks_name_uq ON blocks (society_id, lower(name));
CREATE UNIQUE INDEX blocks_code_uq ON blocks (society_id, lower(code)) WHERE code IS NOT NULL;

CREATE TABLE floors (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    block_id        uuid NOT NULL,
    level           smallint NOT NULL,      -- B2 = -2, B1 = -1, G = 0, 1, 2 … (for sorting)
    label           varchar(10) NOT NULL,   -- 'B2', 'B1', 'G', '1', '2' …   (FR-02)
    is_active       boolean NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    updated_by      uuid REFERENCES users (id),
    FOREIGN KEY (society_id, block_id) REFERENCES blocks (society_id, id),
    UNIQUE (block_id, level),
    UNIQUE (block_id, label),
    UNIQUE (block_id, id)
);

CREATE TABLE flats (
    id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id            uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    block_id              uuid NOT NULL,
    floor_id              uuid NOT NULL,
    flat_number           varchar(20) NOT NULL,
    flat_type_id          uuid,
    area_sqft             numeric(8, 2) CHECK (area_sqft > 0),
    occupancy_status      text NOT NULL DEFAULT 'vacant'
                          CHECK (occupancy_status IN ('vacant', 'owner_occupied', 'rented', 'locked')),
    occupancy_overridden  boolean NOT NULL DEFAULT false,   -- FR-06: admin override stops auto-updates
    billing_party         text CHECK (billing_party IN ('owner', 'tenant')),   -- NULL = settings default
    is_active             boolean NOT NULL DEFAULT true,
    created_at            timestamptz NOT NULL DEFAULT now(),
    updated_at            timestamptz NOT NULL DEFAULT now(),
    created_by            uuid REFERENCES users (id),
    updated_by            uuid REFERENCES users (id),
    FOREIGN KEY (society_id, block_id)     REFERENCES blocks (society_id, id),
    FOREIGN KEY (block_id, floor_id)       REFERENCES floors (block_id, id),   -- floor belongs to the same block
    FOREIGN KEY (society_id, flat_type_id) REFERENCES flat_types (society_id, id),
    UNIQUE (society_id, id)
);
-- RULE-01: flat number unique within its block
CREATE UNIQUE INDEX flats_number_uq ON flats (block_id, lower(flat_number));
CREATE INDEX flats_status_idx ON flats (society_id, occupancy_status) WHERE is_active;
CREATE INDEX flats_floor_idx  ON flats (floor_id);


-- =============================================================================
-- 3. Residents and their links to flats   (BR-03, BR-04, BR-05)
-- =============================================================================

CREATE TABLE residents (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id          uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    user_id             uuid REFERENCES users (id),   -- linked on first OTP login with this mobile
    full_name           varchar(100) NOT NULL CHECK (char_length(btrim(full_name)) BETWEEN 2 AND 100),
    mobile              varchar(10) CHECK (mobile ~ '^[0-9]{10}$'),   -- NULL allowed for family members
                                                                     -- without a phone (children, elders)
    email               citext CHECK (email IS NULL OR email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
    photo_url           text,
    id_proof_type       text CHECK (id_proof_type IN
                            ('aadhaar', 'pan', 'passport', 'driving_licence', 'voter_id', 'other')),
    id_proof_number     text,      -- encrypt in the application; for Aadhaar keep the last 4 digits only
    id_proof_url        text,
    emergency_name      varchar(100),
    emergency_mobile    varchar(10) CHECK (emergency_mobile ~ '^[0-9]{10}$'),
    status              text NOT NULL DEFAULT 'pending'
                        CHECK (status IN ('pending', 'active', 'rejected', 'inactive')),
    anonymised_at       timestamptz,    -- DPDP erasure: personal fields blanked, row and history kept
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    created_by          uuid REFERENCES users (id),
    updated_by          uuid REFERENCES users (id),
    UNIQUE (society_id, id),
    CHECK (id_proof_number IS NULL OR id_proof_type IS NOT NULL),
    CHECK (anonymised_at IS NULL OR (mobile IS NULL AND email IS NULL AND id_proof_number IS NULL))
);
-- RULE-02: a mobile number identifies one person within the apartment
CREATE UNIQUE INDEX residents_mobile_uq ON residents (society_id, mobile) WHERE mobile IS NOT NULL;
-- One residents row per login per apartment
CREATE UNIQUE INDEX residents_user_uq   ON residents (society_id, user_id) WHERE user_id IS NOT NULL;
CREATE INDEX residents_name_idx   ON residents (society_id, lower(full_name) text_pattern_ops);   -- FR-15 search
CREATE INDEX residents_status_idx ON residents (society_id, status);

-- One row per person per flat per stay. Moving out closes the row; a new stay is a new row.
CREATE TABLE flat_residents (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id          uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    flat_id             uuid NOT NULL,
    resident_id         uuid NOT NULL,
    role                text NOT NULL CHECK (role IN ('owner', 'tenant', 'family')),
    household           text NOT NULL CHECK (household IN ('owner', 'tenant')),
                        -- which household a family member belongs to, so a tenant's
                        -- move-out also moves out the tenant's family (FR-39)
    relationship        varchar(30),     -- for family: spouse, child, parent …
    lives_here          boolean NOT NULL DEFAULT true,   -- false for a landlord owner living elsewhere
    is_primary          boolean NOT NULL DEFAULT false,  -- FR-11
    source              text NOT NULL
                        CHECK (source IN ('admin', 'import', 'self_signup', 'owner_invite', 'household')),
    move_in_date        date,
    lease_end_date      date,
    move_out_date       date,
    status              text NOT NULL DEFAULT 'active'
                        CHECK (status IN ('active', 'inactive', 'moved_out')),
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    created_by          uuid REFERENCES users (id),
    updated_by          uuid REFERENCES users (id),
    FOREIGN KEY (society_id, flat_id)     REFERENCES flats (society_id, id),
    FOREIGN KEY (society_id, resident_id) REFERENCES residents (society_id, id),
    UNIQUE (society_id, id),
    CHECK (role = 'family' OR role = household),
    CHECK (role <> 'tenant' OR move_in_date IS NOT NULL),                          -- RULE-06
    CHECK (lease_end_date IS NULL OR role = 'tenant'),
    CHECK (lease_end_date IS NULL OR move_in_date IS NULL OR lease_end_date >= move_in_date),
    CHECK (move_out_date IS NULL OR move_in_date IS NULL OR move_out_date >= move_in_date),
    CHECK (status <> 'moved_out' OR move_out_date IS NOT NULL),
    CHECK (NOT is_primary OR status = 'active')
);
CREATE UNIQUE INDEX flat_residents_open_uq
    ON flat_residents (flat_id, resident_id) WHERE status = 'active';
-- RULE-03 / FR-11: at most one primary contact per flat ("exactly one" is checked by the app)
CREATE UNIQUE INDEX flat_residents_primary_uq
    ON flat_residents (flat_id) WHERE is_primary AND status = 'active';
-- RULE-04: only one active tenant (household head) per flat
CREATE UNIQUE INDEX flat_residents_one_tenant_uq
    ON flat_residents (flat_id) WHERE role = 'tenant' AND status = 'active';
CREATE INDEX flat_residents_resident_idx ON flat_residents (resident_id, status);   -- FR-22
CREATE INDEX flat_residents_flat_idx     ON flat_residents (flat_id, status);
CREATE INDEX flat_residents_lease_idx    ON flat_residents (society_id, lease_end_date)
    WHERE role = 'tenant' AND status = 'active' AND lease_end_date IS NOT NULL;     -- FR-43


-- =============================================================================
-- 4. Join requests and approvals   (BR-07, BR-08, RULE-05)
--    The flat_residents link is created only when a request is approved.
-- =============================================================================

CREATE TABLE resident_requests (
    id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id              uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    flat_id                 uuid NOT NULL,
    resident_id             uuid NOT NULL,
    requested_role          text NOT NULL CHECK (requested_role IN ('owner', 'tenant', 'family')),
    household               text CHECK (household IN ('owner', 'tenant')),
    source                  text NOT NULL CHECK (source IN ('self_signup', 'owner_invite', 'household')),
    invited_by_resident_id  uuid,
    move_in_date            date,
    lease_end_date          date,
    status                  text NOT NULL DEFAULT 'pending'
                            CHECK (status IN ('pending', 'info_requested', 'approved', 'rejected', 'cancelled')),
    decision_reason         text,
    info_request_note       text,
    reviewed_by             uuid REFERENCES users (id),
    reviewed_at             timestamptz,
    flat_resident_id        uuid,
    created_at              timestamptz NOT NULL DEFAULT now(),
    updated_at              timestamptz NOT NULL DEFAULT now(),
    created_by              uuid REFERENCES users (id),
    updated_by              uuid REFERENCES users (id),
    FOREIGN KEY (society_id, flat_id)                REFERENCES flats (society_id, id),
    FOREIGN KEY (society_id, resident_id)            REFERENCES residents (society_id, id),
    FOREIGN KEY (society_id, invited_by_resident_id) REFERENCES residents (society_id, id),
    FOREIGN KEY (society_id, flat_resident_id)       REFERENCES flat_residents (society_id, id),
    CHECK (requested_role <> 'tenant' OR move_in_date IS NOT NULL),           -- RULE-06
    CHECK (requested_role <> 'family' OR household IS NOT NULL),
    CHECK (status <> 'rejected' OR decision_reason IS NOT NULL),               -- FR-36
    CHECK (status <> 'info_requested' OR info_request_note IS NOT NULL),
    CHECK (status <> 'approved' OR flat_resident_id IS NOT NULL),
    CHECK (status IN ('pending', 'cancelled') OR (reviewed_by IS NOT NULL AND reviewed_at IS NOT NULL))
);
CREATE UNIQUE INDEX resident_requests_open_uq
    ON resident_requests (flat_id, resident_id) WHERE status IN ('pending', 'info_requested');
CREATE INDEX resident_requests_queue_idx
    ON resident_requests (society_id, created_at) WHERE status = 'pending';     -- FR-35, FR-38


-- =============================================================================
-- 5. Bulk import   (BR-06, FR-24 – FR-31, PRD §9)
-- =============================================================================

CREATE TABLE import_jobs (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id          uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    file_name           varchar(255) NOT NULL,
    file_url            text NOT NULL,
    file_format         text NOT NULL CHECK (file_format IN ('xlsx', 'csv')),
    file_size_bytes     integer NOT NULL CHECK (file_size_bytes BETWEEN 1 AND 5242880),   -- 5 MB
    status              text NOT NULL DEFAULT 'validating'
                        CHECK (status IN ('validating', 'validated', 'importing', 'completed', 'cancelled', 'failed')),
    total_rows          integer NOT NULL DEFAULT 0 CHECK (total_rows BETWEEN 0 AND 5000),
    ready_rows          integer NOT NULL DEFAULT 0 CHECK (ready_rows >= 0),
    warning_rows        integer NOT NULL DEFAULT 0 CHECK (warning_rows >= 0),
    error_rows          integer NOT NULL DEFAULT 0 CHECK (error_rows >= 0),
    imported_rows       integer NOT NULL DEFAULT 0 CHECK (imported_rows >= 0),
    send_sms_invites    boolean NOT NULL DEFAULT false,
    error_report_url    text,
    uploaded_by         uuid NOT NULL REFERENCES users (id),
    validated_at        timestamptz,
    completed_at        timestamptz,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    UNIQUE (society_id, id),
    CHECK (ready_rows + warning_rows + error_rows <= total_rows)
);
CREATE INDEX import_jobs_history_idx ON import_jobs (society_id, created_at DESC);   -- FR-30

CREATE UNLOGGED TABLE import_job_rows (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id          uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    import_job_id       uuid NOT NULL,
    row_number          integer NOT NULL CHECK (row_number >= 1),
    data                jsonb NOT NULL,
    outcome             text NOT NULL
                        CHECK (outcome IN ('ready', 'warning', 'error', 'imported', 'skipped')),
    flat_id             uuid,
    resident_id         uuid,
    FOREIGN KEY (society_id, import_job_id) REFERENCES import_jobs (society_id, id),
    FOREIGN KEY (society_id, flat_id)       REFERENCES flats (society_id, id),
    FOREIGN KEY (society_id, resident_id)   REFERENCES residents (society_id, id),
    UNIQUE (import_job_id, row_number)
);

CREATE TABLE import_job_issues (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id          uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    import_job_id       uuid NOT NULL,
    row_number          integer NOT NULL CHECK (row_number >= 1),
    column_name         varchar(50),
    severity            text NOT NULL CHECK (severity IN ('warning', 'error')),
    message             text NOT NULL,
    FOREIGN KEY (society_id, import_job_id) REFERENCES import_jobs (society_id, id)
);
CREATE INDEX import_job_issues_job_idx ON import_job_issues (import_job_id, row_number);


-- =============================================================================
-- 6. Audit log   (BR-14, FR-47; retained at least 3 years; append-only)
-- =============================================================================

CREATE TABLE audit_logs (
    id              bigint GENERATED ALWAYS AS IDENTITY,
    society_id      uuid NOT NULL DEFAULT current_society_id() REFERENCES societies (id),
    entity          varchar(50) NOT NULL,    -- table name, e.g. 'flats', 'visits', 'bills'
    entity_id       uuid NOT NULL,
    -- Each module adds its own actions (create, update, deactivate, approve, reject,
    -- request_info, import, move_out, transfer_ownership, anonymise, check_in, issue, …),
    -- so this checks the format rather than a fixed list.
    action          text NOT NULL CHECK (action ~ '^[a-z][a-z_]{1,39}$'),
    actor_user_id   uuid REFERENCES users (id),
    old_value       jsonb,
    new_value       jsonb,
    ip_address      inet,
    user_agent      text,
    created_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (id, created_at)
) PARTITION BY RANGE (created_at);
CREATE INDEX audit_logs_entity_idx ON audit_logs (entity, entity_id, created_at DESC);
CREATE INDEX audit_logs_time_idx   ON audit_logs (society_id, created_at DESC);
CREATE INDEX audit_logs_actor_idx  ON audit_logs (society_id, actor_user_id, created_at DESC);
CREATE INDEX audit_logs_brin_idx   ON audit_logs USING brin (created_at);
SELECT ensure_monthly_partitions('audit_logs', 1, 3);

CREATE TRIGGER audit_logs_no_change
    BEFORE UPDATE OR DELETE ON audit_logs
    FOR EACH ROW EXECUTE FUNCTION audit_append_only();


-- =============================================================================
-- 7. Automatic occupancy status   (FR-06)
--      rented          an active tenant link exists
--      owner_occupied  an active owner-household member lives in the flat
--      vacant          otherwise ('locked' only by admin override)
-- =============================================================================

CREATE FUNCTION recompute_flat_occupancy(p_flat_id uuid) RETURNS void
LANGUAGE sql SET search_path = app AS $$
    UPDATE flats f
       SET occupancy_status = CASE
               WHEN EXISTS (SELECT 1 FROM flat_residents fr
                             WHERE fr.flat_id = f.id AND fr.status = 'active' AND fr.role = 'tenant')
                   THEN 'rented'
               WHEN EXISTS (SELECT 1 FROM flat_residents fr
                             WHERE fr.flat_id = f.id AND fr.status = 'active'
                               AND fr.household = 'owner' AND fr.lives_here)
                   THEN 'owner_occupied'
               ELSE 'vacant'
           END
     WHERE f.id = p_flat_id
       AND NOT f.occupancy_overridden;
$$;

CREATE FUNCTION flat_residents_occupancy_trigger() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        PERFORM recompute_flat_occupancy(OLD.flat_id);
        RETURN NULL;
    END IF;
    PERFORM recompute_flat_occupancy(NEW.flat_id);
    IF TG_OP = 'UPDATE' AND OLD.flat_id <> NEW.flat_id THEN
        PERFORM recompute_flat_occupancy(OLD.flat_id);
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER flat_residents_occupancy
    AFTER INSERT OR UPDATE OF status, role, household, lives_here, flat_id OR DELETE
    ON flat_residents
    FOR EACH ROW EXECUTE FUNCTION flat_residents_occupancy_trigger();


-- =============================================================================
-- 8. Keep resident memberships in step with residents, so a resident can find this
--    apartment at login
-- =============================================================================

CREATE FUNCTION sync_resident_membership() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
BEGIN
    IF TG_OP = 'UPDATE' AND OLD.user_id IS NOT NULL AND OLD.user_id IS DISTINCT FROM NEW.user_id THEN
        UPDATE memberships m
           SET is_active = false
         WHERE m.user_id = OLD.user_id AND m.society_id = OLD.society_id AND m.kind = 'resident';
    END IF;

    IF NEW.user_id IS NOT NULL THEN
        INSERT INTO memberships (user_id, society_id, kind, is_active)
        VALUES (NEW.user_id, NEW.society_id, 'resident', NEW.status = 'active')
        ON CONFLICT (user_id, society_id) WHERE kind = 'resident'
        DO UPDATE SET is_active = EXCLUDED.is_active;
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER residents_membership_sync
    AFTER INSERT OR UPDATE OF user_id, status ON residents
    FOR EACH ROW EXECUTE FUNCTION sync_resident_membership();


-- =============================================================================
-- 9. Views (security_invoker: the caller's row-level security applies)
-- =============================================================================

-- Who currently lives in / is linked to each flat
CREATE VIEW v_current_flat_residents WITH (security_invoker = true) AS
SELECT b.name          AS block_name,
       fl.label        AS floor_label,
       f.id            AS flat_id,
       f.flat_number,
       f.occupancy_status,
       r.id            AS resident_id,
       r.full_name,
       r.mobile,
       r.email,
       r.photo_url,
       fr.id           AS flat_resident_id,
       fr.role,
       fr.household,
       fr.relationship,
       fr.is_primary,
       fr.lives_here,
       fr.move_in_date,
       fr.lease_end_date
  FROM flat_residents fr
  JOIN flats     f  ON f.id  = fr.flat_id
  JOIN blocks    b  ON b.id  = f.block_id
  JOIN floors    fl ON fl.id = f.floor_id
  JOIN residents r  ON r.id  = fr.resident_id
 WHERE fr.status = 'active'
   AND r.status  = 'active';

-- Guard and supervisor directory: name, flat, photo; mobile masked (RULE-09, FR-46)
CREATE VIEW v_guard_directory WITH (security_invoker = true) AS
SELECT block_name,
       flat_id,
       flat_number,
       resident_id,
       full_name,
       photo_url,
       role,
       CASE WHEN mobile IS NULL THEN NULL ELSE 'XXXXXX' || right(mobile, 4) END AS mobile_masked
  FROM v_current_flat_residents
 WHERE lives_here;

-- Occupancy summary report (PRD §13)
CREATE VIEW v_occupancy_summary WITH (security_invoker = true) AS
SELECT b.id   AS block_id,
       b.name AS block_name,
       count(*)                                                     AS total_flats,
       count(*) FILTER (WHERE f.occupancy_status = 'vacant')         AS vacant,
       count(*) FILTER (WHERE f.occupancy_status = 'owner_occupied') AS owner_occupied,
       count(*) FILTER (WHERE f.occupancy_status = 'rented')         AS rented,
       count(*) FILTER (WHERE f.occupancy_status = 'locked')         AS locked
  FROM flats f
  JOIN blocks b ON b.id = f.block_id
 WHERE f.is_active
 GROUP BY b.id, b.name;


-- =============================================================================
-- 10. New apartments get their settings row
-- =============================================================================

CREATE FUNCTION init_society_resident_flat(p_society uuid) RETURNS void
LANGUAGE sql SET search_path = app AS $$
    INSERT INTO settings (society_id) VALUES (p_society);
$$;
REVOKE ALL ON FUNCTION init_society_resident_flat(uuid) FROM PUBLIC;

CREATE TRIGGER societies_init_01_resident_flat
    AFTER INSERT ON societies
    FOR EACH ROW EXECUTE FUNCTION society_init_trigger('init_society_resident_flat');

SELECT init_society_resident_flat(id) FROM societies;   -- apartments that already exist


-- =============================================================================
-- 11. updated_at triggers, isolation and grants
-- =============================================================================

DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY[
        'settings', 'flat_types', 'blocks', 'floors', 'flats', 'residents',
        'flat_residents', 'resident_requests', 'import_jobs'
    ] LOOP
        EXECUTE format(
            'CREATE TRIGGER %I BEFORE UPDATE ON app.%I
                 FOR EACH ROW EXECUTE FUNCTION app.set_updated_at()',
            t || '_updated_at', t);
    END LOOP;
END;
$$;

SELECT enable_society_isolation(t::regclass)
  FROM unnest(ARRAY[
        'settings', 'flat_types', 'blocks', 'floors', 'flats', 'residents', 'flat_residents',
        'resident_requests', 'import_jobs', 'import_job_rows', 'import_job_issues', 'audit_logs'
       ]) AS t;

REVOKE UPDATE ON audit_logs FROM smartgate_api;

SELECT check_society_isolation();
INSERT INTO schema_migrations (version, name) VALUES (1, 'resident_flat');

COMMIT;
