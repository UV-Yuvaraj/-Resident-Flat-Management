-- =============================================================================
-- SMART GATE — Migration 0: schema, roles, platform tables and apartment isolation
-- PostgreSQL 15 or later
--
-- Layout (see docs/DB.md):
--   app        the only schema. Holds the platform tables (logins, apartment profiles,
--              modules, roles, permissions, memberships) and every module's apartment
--              tables. Apartment tables carry society_id and are isolated by row-level
--              security (RLS).
--
-- Roles:
--   the role running this file   owns every object (the migration / owner role).
--                                Table owners bypass RLS, so use it only for
--                                migrations and controlled maintenance jobs.
--   smartgate_api                the API's role. Reads and writes app tables; sees an
--                                apartment's rows only after the transaction sets
--                                app.society_id (see current_society_id below).
--
-- After running: ALTER ROLE smartgate_api LOGIN PASSWORD '…';   (done by ops, not in git)
-- =============================================================================

BEGIN;

-- -----------------------------------------------------------------------------
-- Roles and the schema
-- -----------------------------------------------------------------------------
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'smartgate_api') THEN
        CREATE ROLE smartgate_api NOLOGIN;
    END IF;
END;
$$;

REVOKE CREATE ON SCHEMA public FROM PUBLIC;

CREATE SCHEMA app;
CREATE EXTENSION IF NOT EXISTS citext SCHEMA app;
GRANT USAGE ON SCHEMA app TO smartgate_api;

DO $$
BEGIN
    EXECUTE format('ALTER ROLE smartgate_api IN DATABASE %I SET search_path = app', current_database());
END;
$$;

SET LOCAL search_path TO app;

-- Tables and sequences created later by the owner are usable by the API.
-- No DELETE: records with history are never deleted (RULE-07); the few platform
-- tables that may lose rows are granted DELETE explicitly at the end of this file.
ALTER DEFAULT PRIVILEGES IN SCHEMA app GRANT SELECT, INSERT, UPDATE ON TABLES TO smartgate_api;
ALTER DEFAULT PRIVILEGES IN SCHEMA app GRANT USAGE ON SEQUENCES TO smartgate_api;

CREATE TABLE schema_migrations (
    version         integer PRIMARY KEY CHECK (version >= 0),
    name            varchar(60) NOT NULL,
    applied_at      timestamptz NOT NULL DEFAULT now()
);


-- -----------------------------------------------------------------------------
-- Shared trigger functions
-- -----------------------------------------------------------------------------
CREATE FUNCTION set_updated_at() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;

-- Audit tables are append-only. A DPDP redaction job may update rows after
-- setting app.audit_redaction = 'on' for its transaction.
CREATE FUNCTION audit_append_only() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'UPDATE' AND current_setting('app.audit_redaction', true) = 'on' THEN
        RETURN NEW;
    END IF;
    RAISE EXCEPTION '% is append-only (% refused)', TG_TABLE_NAME, TG_OP;
END;
$$;


-- =============================================================================
-- 1. Logins and profiles
--    One row per person across the whole platform: super admins, staff and residents.
-- =============================================================================

CREATE TABLE users (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    full_name       varchar(100) NOT NULL CHECK (char_length(btrim(full_name)) BETWEEN 2 AND 100),
    mobile          varchar(10) NOT NULL UNIQUE CHECK (mobile ~ '^[0-9]{10}$'),
    email           citext,
    photo_url       text,
    password_hash   text,                     -- staff and super admins on the portal; residents use OTP
    is_super_admin  boolean NOT NULL DEFAULT false,
    status          text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'disabled')),
    last_login_at   timestamptz,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    updated_by      uuid REFERENCES users (id)
);
CREATE UNIQUE INDEX users_email_uq ON users (email) WHERE email IS NOT NULL;
CREATE INDEX users_super_admin_idx ON users (id) WHERE is_super_admin;

-- OTP (PRD §11: 6 digits, valid 5 minutes, 3 attempts, 30-second resend wait)
CREATE TABLE otp_challenges (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    mobile          varchar(10) NOT NULL CHECK (mobile ~ '^[0-9]{10}$'),
    purpose         text NOT NULL CHECK (purpose IN ('login', 'change_mobile')),
    user_id         uuid REFERENCES users (id),
    code_hash       text NOT NULL,
    attempts        smallint NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND 3),
    expires_at      timestamptz NOT NULL,
    consumed_at     timestamptz,
    created_at      timestamptz NOT NULL DEFAULT now(),
    CHECK (expires_at > created_at)
);
CREATE INDEX otp_challenges_mobile_idx ON otp_challenges (mobile, created_at DESC);

-- Push notification tokens (FCM)
CREATE TABLE user_devices (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id         uuid NOT NULL REFERENCES users (id),
    platform        text NOT NULL CHECK (platform IN ('android', 'ios', 'web')),
    fcm_token       text NOT NULL UNIQUE,
    last_seen_at    timestamptz NOT NULL DEFAULT now(),
    created_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX user_devices_user_idx ON user_devices (user_id);


-- =============================================================================
-- 2. Apartments (societies) and their profiles
-- =============================================================================

CREATE TABLE plans (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code            varchar(30) NOT NULL UNIQUE,
    name            varchar(100) NOT NULL,
    max_flats       integer CHECK (max_flats > 0),        -- NULL = unlimited
    is_active       boolean NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now()
);

-- Inserting a row creates the apartment: triggers added by each migration create its
-- default rows (settings, main gate, ticket categories …) and switch on the core module.
CREATE TABLE societies (
    id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code                  varchar(30) NOT NULL UNIQUE
                          CHECK (code ~ '^[a-z0-9][a-z0-9-]{2,29}$'),   -- e.g. green-park
    name                  varchar(150) NOT NULL,
    registration_number   varchar(50),                -- society / association registration
    address_line1         varchar(200),
    address_line2         varchar(200),
    city                  varchar(100),
    state                 varchar(100),
    pincode               varchar(6) CHECK (pincode ~ '^[0-9]{6}$'),
    contact_name          varchar(100),
    contact_mobile        varchar(10) CHECK (contact_mobile ~ '^[0-9]{10}$'),
    contact_email         citext,
    logo_url              text,
    plan_id               uuid REFERENCES plans (id),
    plan_valid_until      date,
    status                text NOT NULL DEFAULT 'active'
                          CHECK (status IN ('active', 'suspended', 'closed')),
    created_at            timestamptz NOT NULL DEFAULT now(),
    updated_at            timestamptz NOT NULL DEFAULT now(),
    created_by            uuid REFERENCES users (id),
    updated_by            uuid REFERENCES users (id)
);


-- =============================================================================
-- 3. Apartment isolation
--    Every apartment table has society_id, row-level security and the policy below.
--    The API starts every apartment request with
--        BEGIN;
--        SELECT set_config('app.society_id', '<society uuid>', true);   -- ends with the transaction
--    and then sees and writes only that apartment's rows.
-- =============================================================================

-- The apartment this transaction works in. Fails when none is set, so a request that
-- forgot to choose an apartment gets an error instead of the wrong (or no) data.
CREATE FUNCTION current_society_id() RETURNS uuid
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v text := current_setting('app.society_id', true);
BEGIN
    IF v IS NULL OR v = '' THEN
        RAISE EXCEPTION 'no apartment selected: set app.society_id for this transaction'
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    RETURN v::uuid;
END;
$$;

-- Turn on row-level security for one apartment table. Every migration calls this for
-- each table it creates. (SELECT …) makes PostgreSQL read the setting once per query.
CREATE FUNCTION enable_society_isolation(p_table regclass) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format('ALTER TABLE %s ENABLE ROW LEVEL SECURITY', p_table);
    EXECUTE format(
        'CREATE POLICY society_isolation ON %s
             USING (society_id = (SELECT app.current_society_id()))
             WITH CHECK (society_id = (SELECT app.current_society_id()))', p_table);
END;
$$;
REVOKE ALL ON FUNCTION enable_society_isolation(regclass) FROM PUBLIC;

-- Safety net run at the end of every migration:
--   * every table with a society_id column is isolated, except the platform tables
--     listed here (the API reads those across apartments, e.g. to list memberships);
--   * every view runs with the caller's rights (security_invoker), so RLS applies to it.
--     Views named v_platform_* are the deliberate exceptions: they run as the owner and
--     read across apartments for the super admin.
CREATE FUNCTION check_society_isolation() RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    v_name text;
BEGIN
    FOR v_name IN
        SELECT c.relname
          FROM pg_class c
          JOIN pg_namespace n ON n.oid = c.relnamespace AND n.nspname = 'app'
          JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = 'society_id' AND NOT a.attisdropped
         WHERE c.relkind IN ('r', 'p')
           AND NOT c.relispartition
           AND c.relname NOT IN ('society_modules', 'roles', 'society_role_modules',
                                 'memberships', 'platform_audit_logs',
                                 'society_subscriptions', 'platform_invoices', 'platform_payments')
           AND (NOT c.relrowsecurity
                OR NOT EXISTS (SELECT 1 FROM pg_policy p
                                WHERE p.polrelid = c.oid AND p.polname = 'society_isolation'))
    LOOP
        RAISE EXCEPTION 'apartment table % has no society_isolation policy; call enable_society_isolation', v_name;
    END LOOP;

    FOR v_name IN
        SELECT c.relname
          FROM pg_class c
          JOIN pg_namespace n ON n.oid = c.relnamespace AND n.nspname = 'app'
         WHERE c.relkind = 'v'
           AND c.relname NOT LIKE 'v\_platform\_%'
           AND coalesce(array_to_string(c.reloptions, ','), '') !~ 'security_invoker=(true|on|yes|1)'
    LOOP
        RAISE EXCEPTION 'view % must be created WITH (security_invoker = true)', v_name;
    END LOOP;
END;
$$;

-- Create monthly partitions (+ a _default catch-all) for a range-partitioned apartment table.
-- Works for both date and timestamptz partition keys, and isolates every child partition
-- by revoking direct smartgate_api access (queries must go through the RLS-protected parent).
CREATE FUNCTION ensure_monthly_partitions(
    p_table text,
    p_months_back integer DEFAULT 1,
    p_months_ahead integer DEFAULT 3
) RETURNS void
LANGUAGE plpgsql SET search_path = app AS $$
DECLARE
    v_oid        regclass := ('app.' || p_table)::regclass;
    v_col_type   text;
    v_start_mon  date := date_trunc('month', current_date)::date;
    v_mon        date;
    v_next_mon   date;
    v_part_name  text;
    v_from_lit   text;
    v_to_lit     text;
    v_def_name   text := p_table || '_default';
BEGIN
    SELECT format_type(a.atttypid, a.atttypmod)
      INTO v_col_type
      FROM pg_partitioned_table pt
      JOIN pg_attribute a ON a.attrelid = pt.partrelid AND a.attnum = pt.partattrs[0]
     WHERE pt.partrelid = v_oid;

    IF v_col_type IS NULL THEN
        RAISE EXCEPTION 'table app.% is not range-partitioned on a column', p_table;
    END IF;

    IF to_regclass('app.' || v_def_name) IS NULL THEN
        EXECUTE format('CREATE TABLE app.%I PARTITION OF app.%I DEFAULT', v_def_name, p_table);
        EXECUTE format('REVOKE ALL ON TABLE app.%I FROM smartgate_api', v_def_name);
    END IF;

    FOR i IN (-p_months_back)..p_months_ahead LOOP
        v_mon := (v_start_mon + make_interval(months => i))::date;
        v_next_mon := (v_mon + interval '1 month')::date;
        v_part_name := format('%s_%s', p_table, to_char(v_mon, 'YYYY_MM'));

        IF to_regclass('app.' || v_part_name) IS NULL THEN
            IF v_col_type = 'date' THEN
                v_from_lit := quote_literal(v_mon::text);
                v_to_lit   := quote_literal(v_next_mon::text);
            ELSE
                v_from_lit := quote_literal(v_mon::text || ' 00:00:00+00');
                v_to_lit   := quote_literal(v_next_mon::text || ' 00:00:00+00');
            END IF;

            EXECUTE format(
                'CREATE TABLE app.%I PARTITION OF app.%I FOR VALUES FROM (%s) TO (%s)',
                v_part_name, p_table, v_from_lit, v_to_lit
            );
            EXECUTE format('REVOKE ALL ON TABLE app.%I FROM smartgate_api', v_part_name);
        END IF;
    END LOOP;
END;
$$;
REVOKE ALL ON FUNCTION ensure_monthly_partitions(text, integer, integer) FROM PUBLIC;

-- Creating an apartment: each module migration adds an AFTER INSERT trigger on
-- societies that calls its init_society_<module>(society_id) function through this
-- dispatcher. It runs as the owner, so the API can create an apartment without being
-- inside it, and the init functions stay closed to the API.
CREATE FUNCTION society_init_trigger() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, pg_temp AS $$
BEGIN
    EXECUTE format('SELECT app.%I($1)', TG_ARGV[0]) USING NEW.id;
    RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION society_init_trigger() FROM PUBLIC;


-- =============================================================================
-- 4. Modules and access control (configured by the super admin)
--    Reference data (modules, permissions, default roles) is in db/seed.sql.
--    The database stores the configuration and refuses combinations that break
--    business rules; the API checks permissions on every action (FR-45).
-- =============================================================================

-- Product modules: Resident & Flat, Visitor & Gate, Billing …
CREATE TABLE modules (
    code            varchar(40) PRIMARY KEY CHECK (code ~ '^[a-z][a-z0-9_]{1,39}$'),
    name            varchar(100) NOT NULL,
    description     text,
    is_core         boolean NOT NULL DEFAULT false,      -- always on; cannot be disabled
    config_schema   jsonb,                               -- JSON Schema for society_modules.config (API validates)
    default_config  jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(default_config) = 'object'),
    sort_order      smallint NOT NULL DEFAULT 0,
    is_active       boolean NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE module_dependencies (
    module_code     varchar(40) NOT NULL REFERENCES modules (code),
    requires_code   varchar(40) NOT NULL REFERENCES modules (code),
    PRIMARY KEY (module_code, requires_code),
    CHECK (module_code <> requires_code)
);

-- Which modules each apartment has, and their super-admin-level configuration.
-- Disabling a module hides it; its data is kept.
CREATE TABLE society_modules (
    society_id      uuid NOT NULL REFERENCES societies (id),
    module_code     varchar(40) NOT NULL REFERENCES modules (code),
    is_enabled      boolean NOT NULL DEFAULT true,
    config          jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(config) = 'object'),
    enabled_at      timestamptz,
    disabled_at     timestamptz,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    updated_by      uuid REFERENCES users (id),
    PRIMARY KEY (society_id, module_code)
);

-- Every action that can be allowed or refused, e.g. resident_flat.residents.update.
-- "delete" always means deactivate (RULE-07).
-- allowed_base_codes is a guardrail: when set, only roles based on these may hold it.
CREATE TABLE permissions (
    code                varchar(100) PRIMARY KEY,
    module_code         varchar(40) NOT NULL REFERENCES modules (code),
    resource            varchar(40) NOT NULL CHECK (resource ~ '^[a-z][a-z0-9_]*$'),
    action              text NOT NULL CHECK (action IN (
                            'create', 'read', 'update', 'delete',
                            'approve', 'import', 'export', 'move_out', 'transfer', 'view_full',
                            'assign', 'comment', 'issue', 'refund', 'vote')),
    description         text NOT NULL,
    allowed_base_codes  text[],                -- NULL = any role
    guardrail_reason    text,                  -- shown in the portal when a grant is refused
    created_at          timestamptz NOT NULL DEFAULT now(),
    UNIQUE (module_code, resource, action),
    CHECK (code = module_code || '.' || resource || '.' || action),
    CHECK (allowed_base_codes IS NULL OR guardrail_reason IS NOT NULL)
);

-- Roles (access profiles).
--   society_id NULL      a default role the super admin maintains for all apartments
--   society_id set       a role for one apartment (custom staff role, or a resident
--                        role customised for that apartment)
--   base_code            the built-in role it behaves like; guardrails check this,
--                        so a custom "Night guard" is still a guard
CREATE TABLE roles (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id      uuid REFERENCES societies (id),
    code            varchar(40) NOT NULL CHECK (code ~ '^[a-z][a-z0-9_]{1,39}$'),
    name            varchar(80) NOT NULL,
    description     text,
    kind            text NOT NULL CHECK (kind IN ('staff', 'resident')),
    base_code       text NOT NULL CHECK (base_code IN (
                        'society_admin', 'accountant', 'security_supervisor', 'guard', 'facility_manager',
                        'owner', 'tenant', 'family')),
    is_system       boolean NOT NULL DEFAULT false,   -- the eight defaults; not renamed or removed
    is_active       boolean NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    updated_by      uuid REFERENCES users (id),
    CHECK ((kind = 'resident') = (base_code IN ('owner', 'tenant', 'family'))),
    -- a resident role keeps its code (owner / tenant / family) so flat roles map onto it
    CHECK (kind = 'staff' OR code = base_code),
    CHECK (NOT is_system OR (society_id IS NULL AND code = base_code))
);
CREATE UNIQUE INDEX roles_code_uq ON roles (society_id, code) NULLS NOT DISTINCT;

CREATE TABLE role_permissions (
    role_id         uuid NOT NULL REFERENCES roles (id),
    permission_code varchar(100) NOT NULL REFERENCES permissions (code),
    scope           text NOT NULL DEFAULT 'all' CHECK (scope IN ('all', 'own_flat', 'self')),
    created_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    PRIMARY KEY (role_id, permission_code)
);
CREATE INDEX role_permissions_permission_idx ON role_permissions (permission_code);

-- Which modules each role sees in an apartment (menus, screens, API endpoints).
--   Layer 1  society_modules         the super admin switches a module on for the apartment
--   Layer 2  society_role_modules    the super admin or the apartment's admin picks which
--                                    roles see it (society-admin roles always see all)
--   Layer 3  role_permissions        what the role may do inside a module it can see
-- Keyed by role code, so an apartment's own version of owner / tenant / family keeps
-- the same module list.
CREATE TABLE society_role_modules (
    society_id      uuid NOT NULL REFERENCES societies (id),
    role_code       varchar(40) NOT NULL,
    module_code     varchar(40) NOT NULL REFERENCES modules (code),
    created_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    PRIMARY KEY (society_id, role_code, module_code)
);
CREATE INDEX society_role_modules_module_idx ON society_role_modules (society_id, module_code);

-- Suggested module lists for the default roles, copied into an apartment when a
-- module is first switched on there. The apartment can change its copy freely.
CREATE TABLE role_module_defaults (
    role_code       varchar(40) NOT NULL CHECK (role_code IN
                        ('accountant', 'security_supervisor', 'guard', 'facility_manager',
                         'owner', 'tenant', 'family')),
    module_code     varchar(40) NOT NULL REFERENCES modules (code),
    PRIMARY KEY (role_code, module_code)
);

-- Which apartments a login may enter, and as what.
--   staff     created by a super admin; role_id says which role
--   resident  maintained automatically from the residents table; what a resident may
--             do comes from their role in each flat (owner / tenant / family)
CREATE TABLE memberships (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id         uuid NOT NULL REFERENCES users (id),
    society_id      uuid NOT NULL REFERENCES societies (id),
    kind            text NOT NULL CHECK (kind IN ('staff', 'resident')),
    role_id         uuid REFERENCES roles (id),
    is_active       boolean NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    updated_by      uuid REFERENCES users (id),
    CHECK ((kind = 'staff') = (role_id IS NOT NULL))
);
CREATE UNIQUE INDEX memberships_staff_uq    ON memberships (user_id, society_id, role_id) WHERE kind = 'staff';
CREATE UNIQUE INDEX memberships_resident_uq ON memberships (user_id, society_id) WHERE kind = 'resident';
CREATE INDEX memberships_user_idx    ON memberships (user_id) WHERE is_active;
CREATE INDEX memberships_society_idx ON memberships (society_id) WHERE is_active;

-- Profile-level changes for one person: add or remove single permissions on top of their role.
-- Residents can only have permissions removed.
CREATE TABLE membership_permission_overrides (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    membership_id   uuid NOT NULL REFERENCES memberships (id),
    permission_code varchar(100) NOT NULL REFERENCES permissions (code),
    effect          text NOT NULL CHECK (effect IN ('allow', 'deny')),
    scope           text CHECK (scope IN ('all', 'own_flat', 'self')),
    reason          text NOT NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES users (id),
    UNIQUE (membership_id, permission_code),
    CHECK ((effect = 'allow') = (scope IS NOT NULL))
);

-- Guardrails ------------------------------------------------------------------

-- Modules: core modules stay on; dependencies must be on first, and stay on while used.
CREATE FUNCTION check_society_module() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
BEGIN
    IF NEW.is_enabled THEN
        IF EXISTS (SELECT 1 FROM module_dependencies d
                    WHERE d.module_code = NEW.module_code
                      AND NOT EXISTS (SELECT 1 FROM society_modules sm
                                       WHERE sm.society_id = NEW.society_id
                                         AND sm.module_code = d.requires_code
                                         AND sm.is_enabled)) THEN
            RAISE EXCEPTION 'module % needs its required modules enabled first', NEW.module_code;
        END IF;
        IF TG_OP = 'INSERT' THEN
            NEW.enabled_at := now();
        ELSIF NOT OLD.is_enabled THEN
            NEW.enabled_at := now();
        END IF;
        NEW.disabled_at := NULL;
    ELSE
        IF EXISTS (SELECT 1 FROM modules m WHERE m.code = NEW.module_code AND m.is_core) THEN
            RAISE EXCEPTION 'core module % cannot be disabled', NEW.module_code;
        END IF;
        IF EXISTS (SELECT 1 FROM module_dependencies d
                     JOIN society_modules sm
                       ON sm.module_code = d.module_code
                      AND sm.society_id = NEW.society_id
                      AND sm.is_enabled
                    WHERE d.requires_code = NEW.module_code) THEN
            RAISE EXCEPTION 'disable the modules that depend on % first', NEW.module_code;
        END IF;
        NEW.disabled_at := now();
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER society_modules_check
    BEFORE INSERT OR UPDATE OF is_enabled ON society_modules
    FOR EACH ROW EXECUTE FUNCTION check_society_module();

-- When a module is first switched on for an apartment, give the default roles their
-- suggested access to it. If the apartment already has a module list for it (the
-- module was switched off and on again), that list is kept.
CREATE FUNCTION apply_role_module_defaults() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
BEGIN
    IF NOT NEW.is_enabled THEN
        RETURN NULL;
    END IF;
    IF TG_OP = 'UPDATE' AND OLD.is_enabled THEN
        RETURN NULL;
    END IF;
    IF EXISTS (SELECT 1 FROM society_role_modules srm
                WHERE srm.society_id = NEW.society_id AND srm.module_code = NEW.module_code) THEN
        RETURN NULL;
    END IF;
    INSERT INTO society_role_modules (society_id, role_code, module_code, created_by)
    SELECT NEW.society_id, d.role_code, d.module_code, NEW.updated_by
      FROM role_module_defaults d
     WHERE d.module_code = NEW.module_code;
    RETURN NULL;
END;
$$;
CREATE TRIGGER society_modules_defaults
    AFTER INSERT OR UPDATE OF is_enabled ON society_modules
    FOR EACH ROW EXECUTE FUNCTION apply_role_module_defaults();

-- Roles: an apartment's own staff role must use a new code. Default codes are reserved,
-- except owner / tenant / family, which an apartment may customise under the same code.
CREATE FUNCTION check_role() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
BEGIN
    IF NEW.society_id IS NOT NULL AND NEW.kind = 'staff'
       AND EXISTS (SELECT 1 FROM roles r WHERE r.society_id IS NULL AND r.code = NEW.code) THEN
        RAISE EXCEPTION 'role code % is reserved for the default role; choose another code', NEW.code;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER roles_check
    BEFORE INSERT OR UPDATE OF code, kind, society_id ON roles
    FOR EACH ROW EXECUTE FUNCTION check_role();

-- Module visibility: only modules the apartment has switched on, only roles that exist
-- for the apartment, and never for society-admin roles (they always see everything).
CREATE FUNCTION check_society_role_module() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
DECLARE
    v_base text;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM society_modules sm
                    WHERE sm.society_id = NEW.society_id AND sm.module_code = NEW.module_code
                      AND sm.is_enabled) THEN
        RAISE EXCEPTION 'module % is not switched on for this apartment', NEW.module_code;
    END IF;
    SELECT r.base_code INTO v_base
      FROM roles r
     WHERE r.code = NEW.role_code AND r.is_active
       AND (r.society_id = NEW.society_id OR r.society_id IS NULL)
     ORDER BY r.society_id NULLS LAST
     LIMIT 1;
    IF v_base IS NULL THEN
        RAISE EXCEPTION 'role % does not exist for this apartment', NEW.role_code;
    END IF;
    IF v_base = 'society_admin' THEN
        RAISE EXCEPTION 'society admin roles always see every module that is switched on';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER society_role_modules_check
    BEFORE INSERT OR UPDATE ON society_role_modules
    FOR EACH ROW EXECUTE FUNCTION check_society_role_module();

-- Role permissions: respect each permission's allowed roles; resident roles never get
-- scope 'all' (residents see only their own flat or themselves).
CREATE FUNCTION check_role_permission() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
DECLARE
    v_kind    text;
    v_base    text;
    v_allowed text[];
    v_reason  text;
BEGIN
    SELECT r.kind, r.base_code INTO v_kind, v_base FROM roles r WHERE r.id = NEW.role_id;
    SELECT p.allowed_base_codes, p.guardrail_reason INTO v_allowed, v_reason
      FROM permissions p WHERE p.code = NEW.permission_code;
    IF v_allowed IS NOT NULL AND NOT (v_base = ANY (v_allowed)) THEN
        RAISE EXCEPTION 'permission % cannot be given to % roles: %', NEW.permission_code, v_base, v_reason;
    END IF;
    IF v_kind = 'resident' AND NEW.scope = 'all' THEN
        RAISE EXCEPTION 'resident roles are limited to their own flat or themselves (permission %)', NEW.permission_code;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER role_permissions_check
    BEFORE INSERT OR UPDATE ON role_permissions
    FOR EACH ROW EXECUTE FUNCTION check_role_permission();

-- Memberships: a staff membership needs an active staff role of the same apartment
-- (or a default role).
CREATE FUNCTION check_membership() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
DECLARE
    v_kind    text;
    v_society uuid;
BEGIN
    IF NEW.kind = 'staff' THEN
        SELECT r.kind, r.society_id INTO v_kind, v_society FROM roles r
         WHERE r.id = NEW.role_id AND r.is_active;
        IF v_kind IS DISTINCT FROM 'staff' THEN
            RAISE EXCEPTION 'a staff login needs an active staff role';
        END IF;
        IF v_society IS NOT NULL AND v_society <> NEW.society_id THEN
            RAISE EXCEPTION 'that role belongs to another apartment';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER memberships_check
    BEFORE INSERT OR UPDATE OF kind, role_id, society_id ON memberships
    FOR EACH ROW EXECUTE FUNCTION check_membership();

-- Overrides: an added permission obeys the same guardrails as the person's role.
CREATE FUNCTION check_permission_override() RETURNS trigger
LANGUAGE plpgsql SET search_path = app AS $$
DECLARE
    v_kind    text;
    v_base    text;
    v_allowed text[];
    v_reason  text;
BEGIN
    IF NEW.effect = 'deny' THEN
        RETURN NEW;
    END IF;
    SELECT m.kind, r.base_code INTO v_kind, v_base
      FROM memberships m LEFT JOIN roles r ON r.id = m.role_id
     WHERE m.id = NEW.membership_id;
    IF v_kind = 'resident' THEN
        RAISE EXCEPTION 'residents can only have permissions removed, not added';
    END IF;
    SELECT p.allowed_base_codes, p.guardrail_reason INTO v_allowed, v_reason
      FROM permissions p WHERE p.code = NEW.permission_code;
    IF v_allowed IS NOT NULL AND NOT (v_base = ANY (v_allowed)) THEN
        RAISE EXCEPTION 'permission % cannot be given to % roles: %', NEW.permission_code, v_base, v_reason;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER permission_overrides_check
    BEFORE INSERT OR UPDATE ON membership_permission_overrides
    FOR EACH ROW EXECUTE FUNCTION check_permission_override();

-- What the API reads ----------------------------------------------------------

-- The roles that apply in each active apartment: its own roles, plus every default role
-- it hasn't replaced with its own version.
CREATE VIEW v_society_roles WITH (security_invoker = true) AS
SELECT s.id AS society_id, r.id AS role_id, r.code AS role_code, r.kind, r.base_code
  FROM societies s
  JOIN roles r
    ON r.is_active
   AND (r.society_id = s.id
        OR (r.society_id IS NULL
            AND NOT EXISTS (SELECT 1 FROM roles o
                             WHERE o.society_id = s.id AND o.code = r.code)))
 WHERE s.status = 'active';

-- Modules each role sees in each apartment: switched on for the apartment AND
-- (a society-admin role OR assigned to the role).
CREATE VIEW v_role_modules WITH (security_invoker = true) AS
SELECT sr.society_id, sr.role_code, sr.kind, sm.module_code
  FROM v_society_roles sr
  JOIN society_modules sm ON sm.society_id = sr.society_id AND sm.is_enabled
 WHERE sr.base_code = 'society_admin'
    OR EXISTS (SELECT 1 FROM society_role_modules srm
                WHERE srm.society_id = sr.society_id
                  AND srm.role_code = sr.role_code
                  AND srm.module_code = sm.module_code);

-- Menu for a staff login: the modules their role sees in that apartment
CREATE VIEW v_staff_modules WITH (security_invoker = true) AS
SELECT m.id AS membership_id, m.user_id, m.society_id, vm.module_code
  FROM memberships m
  JOIN roles r          ON r.id = m.role_id AND r.is_active
  JOIN v_role_modules vm ON vm.society_id = m.society_id AND vm.role_code = r.code
 WHERE m.kind = 'staff' AND m.is_active;

-- Staff: role permissions + added permissions − removed permissions, only inside
-- modules the role can see. If a permission appears with two scopes, the API uses
-- the wider one.
CREATE VIEW v_staff_permissions WITH (security_invoker = true) AS
WITH staff AS (
    SELECT m.id AS membership_id, m.user_id, m.society_id, r.id AS role_id, r.code AS role_code
      FROM memberships m
      JOIN roles r ON r.id = m.role_id AND r.is_active
     WHERE m.kind = 'staff' AND m.is_active
), granted AS (
    SELECT st.membership_id, st.user_id, st.society_id, st.role_code, rp.permission_code, rp.scope
      FROM staff st
      JOIN role_permissions rp ON rp.role_id = st.role_id
    UNION
    SELECT st.membership_id, st.user_id, st.society_id, st.role_code, o.permission_code, o.scope
      FROM staff st
      JOIN membership_permission_overrides o
        ON o.membership_id = st.membership_id AND o.effect = 'allow'
)
SELECT g.membership_id, g.user_id, g.society_id, p.module_code, g.permission_code, g.scope
  FROM granted g
  JOIN permissions p     ON p.code = g.permission_code
  JOIN v_role_modules vm ON vm.society_id = g.society_id
                        AND vm.role_code = g.role_code
                        AND vm.module_code = p.module_code
 WHERE NOT EXISTS (SELECT 1 FROM membership_permission_overrides d
                    WHERE d.membership_id = g.membership_id
                      AND d.permission_code = g.permission_code
                      AND d.effect = 'deny');

-- Residents: permissions of owner / tenant / family in each apartment, only inside
-- modules that role can see. The API combines this with the person's role in the flat
-- being accessed, and with any 'deny' overrides.
CREATE VIEW v_resident_role_permissions WITH (security_invoker = true) AS
SELECT sr.society_id, sr.role_code, p.module_code, rp.permission_code, rp.scope
  FROM v_society_roles sr
  JOIN role_permissions rp ON rp.role_id = sr.role_id
  JOIN permissions p       ON p.code = rp.permission_code
  JOIN v_role_modules vm   ON vm.society_id = sr.society_id
                          AND vm.role_code = sr.role_code
                          AND vm.module_code = p.module_code
 WHERE sr.kind = 'resident';


-- =============================================================================
-- 5. Platform audit log (changes inside an apartment go to audit_logs, migration 1)
-- =============================================================================

CREATE TABLE platform_audit_logs (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    society_id      uuid REFERENCES societies (id),
    entity          varchar(50) NOT NULL,           -- 'society', 'user', 'membership', 'plan'
    entity_id       uuid NOT NULL,
    action          text NOT NULL CHECK (action IN (
                        'create', 'update', 'suspend', 'reactivate', 'close',
                        'grant_role', 'revoke_role', 'grant_super_admin', 'revoke_super_admin',
                        'disable_login', 'enable_login', 'anonymise',
                        'enable_module', 'disable_module', 'update_module_config',
                        'create_role', 'update_role', 'grant_permission', 'revoke_permission',
                        'add_override', 'remove_override', 'show_module', 'hide_module')),
    actor_user_id   uuid REFERENCES users (id),
    old_value       jsonb,
    new_value       jsonb,
    ip_address      inet,
    user_agent      text,
    created_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX platform_audit_entity_idx  ON platform_audit_logs (entity, entity_id, created_at DESC);
CREATE INDEX platform_audit_society_idx ON platform_audit_logs (society_id, created_at DESC);

CREATE TRIGGER platform_audit_logs_no_change
    BEFORE UPDATE OR DELETE ON platform_audit_logs
    FOR EACH ROW EXECUTE FUNCTION audit_append_only();


-- =============================================================================
-- 6. A new apartment starts with its core modules switched on
-- =============================================================================

CREATE FUNCTION init_society_platform(p_society uuid) RETURNS void
LANGUAGE sql SET search_path = app AS $$
    INSERT INTO society_modules (society_id, module_code, is_enabled, config)
    SELECT p_society, m.code, true, m.default_config
      FROM modules m
     WHERE m.is_core AND m.is_active
    ON CONFLICT (society_id, module_code) DO NOTHING;
$$;
REVOKE ALL ON FUNCTION init_society_platform(uuid) FROM PUBLIC;

-- Triggers fire in name order, so the numbers keep the modules' order
CREATE TRIGGER societies_init_00_platform
    AFTER INSERT ON societies
    FOR EACH ROW EXECUTE FUNCTION society_init_trigger('init_society_platform');


-- =============================================================================
-- 7. updated_at triggers and grants
-- =============================================================================

DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['users', 'plans', 'societies', 'memberships',
                             'modules', 'society_modules', 'roles'] LOOP
        EXECUTE format(
            'CREATE TRIGGER %I BEFORE UPDATE ON app.%I
                 FOR EACH ROW EXECUTE FUNCTION app.set_updated_at()',
            t || '_updated_at', t);
    END LOOP;
END;
$$;

-- Short-lived auth rows may be deleted
GRANT DELETE ON otp_challenges, user_devices TO smartgate_api;
-- Taking a permission away removes its row; the platform audit log keeps the history
GRANT DELETE ON role_permissions, membership_permission_overrides, society_role_modules TO smartgate_api;
REVOKE UPDATE ON platform_audit_logs FROM smartgate_api;
-- Migration bookkeeping is for the owner only
REVOKE ALL ON schema_migrations FROM smartgate_api;

SELECT check_society_isolation();
INSERT INTO schema_migrations (version, name) VALUES (0, 'platform');

COMMIT;
