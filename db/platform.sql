-- =============================================================================
-- SMART GATE — Platform schema (run once per database)
-- PostgreSQL 15 or later
--
-- Layout (see docs/DB.md):
--   platform        logins, super admins, apartment profiles, who may enter which apartment
--   extensions      shared extensions (citext)
--   apt_<code>      one schema per apartment, created by db/provision_apartment.sql
--                   from db/tenant/schema.sql
--
-- Roles:
--   the role running this file   owns every object (call it the migration/owner role;
--                                it needs CREATEROLE to provision apartments)
--   smartgate_api                the API's role. NOINHERIT: it can use platform tables,
--                                and reaches an apartment only after SET ROLE apt_<code>_rw
--   smartgate_tenant             privileges every apartment role shares (read user names)
--   apt_<code>_rw                one per apartment, created during provisioning
--
-- After running: ALTER ROLE smartgate_api LOGIN PASSWORD '…';   (done by ops, not in git)
-- =============================================================================

BEGIN;

-- -----------------------------------------------------------------------------
-- Roles
-- -----------------------------------------------------------------------------
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'smartgate_api') THEN
        CREATE ROLE smartgate_api NOLOGIN NOINHERIT;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'smartgate_tenant') THEN
        CREATE ROLE smartgate_tenant NOLOGIN;
    END IF;
END;
$$;

REVOKE CREATE ON SCHEMA public FROM PUBLIC;

CREATE SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS citext SCHEMA extensions;
GRANT USAGE ON SCHEMA extensions TO smartgate_api, smartgate_tenant;

CREATE SCHEMA platform;
GRANT USAGE ON SCHEMA platform TO smartgate_api, smartgate_tenant;

SET LOCAL search_path TO platform, extensions;


-- -----------------------------------------------------------------------------
-- Shared trigger functions (also used by every apartment schema)
-- -----------------------------------------------------------------------------
CREATE FUNCTION platform.set_updated_at() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;

-- Audit tables are append-only. A DPDP redaction job may update rows after
-- setting app.audit_redaction = 'on' for its transaction.
CREATE FUNCTION platform.audit_append_only() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'UPDATE' AND current_setting('app.audit_redaction', true) = 'on' THEN
        RETURN NEW;
    END IF;
    RAISE EXCEPTION '%.audit_logs is append-only (% refused)', TG_TABLE_SCHEMA, TG_OP;
END;
$$;


-- =============================================================================
-- 1. Logins and profiles
--    One row per person across the whole platform: super admins, staff and residents.
-- =============================================================================

CREATE TABLE platform.users (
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
    created_by      uuid REFERENCES platform.users (id),
    updated_by      uuid REFERENCES platform.users (id)
);
CREATE UNIQUE INDEX users_email_uq ON platform.users (email) WHERE email IS NOT NULL;
CREATE INDEX users_super_admin_idx ON platform.users (id) WHERE is_super_admin;

-- OTP (PRD §11: 6 digits, valid 5 minutes, 3 attempts, 30-second resend wait)
CREATE TABLE platform.otp_challenges (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    mobile          varchar(10) NOT NULL CHECK (mobile ~ '^[0-9]{10}$'),
    purpose         text NOT NULL CHECK (purpose IN ('login', 'change_mobile')),
    user_id         uuid REFERENCES platform.users (id),
    code_hash       text NOT NULL,
    attempts        smallint NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND 3),
    expires_at      timestamptz NOT NULL,
    consumed_at     timestamptz,
    created_at      timestamptz NOT NULL DEFAULT now(),
    CHECK (expires_at > created_at)
);
CREATE INDEX otp_challenges_mobile_idx ON platform.otp_challenges (mobile, created_at DESC);

-- Push notification tokens (FCM)
CREATE TABLE platform.user_devices (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id         uuid NOT NULL REFERENCES platform.users (id),
    platform        text NOT NULL CHECK (platform IN ('android', 'ios', 'web')),
    fcm_token       text NOT NULL UNIQUE,
    last_seen_at    timestamptz NOT NULL DEFAULT now(),
    created_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX user_devices_user_idx ON platform.user_devices (user_id);


-- =============================================================================
-- 2. Apartments (societies) and their profiles
-- =============================================================================

CREATE TABLE platform.plans (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code            varchar(30) NOT NULL UNIQUE,
    name            varchar(100) NOT NULL,
    max_flats       integer CHECK (max_flats > 0),        -- NULL = unlimited
    is_active       boolean NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE platform.societies (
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
    plan_id               uuid REFERENCES platform.plans (id),
    plan_valid_until      date,
    schema_name           varchar(44) NOT NULL UNIQUE
                          CHECK (schema_name ~ '^apt_[a-z0-9_]{3,40}$'),  -- set once, never renamed
    schema_version        integer NOT NULL DEFAULT 0,  -- latest tenant migration applied
    status                text NOT NULL DEFAULT 'provisioning'
                          CHECK (status IN ('provisioning', 'active', 'suspended', 'closed')),
    activated_at          timestamptz,
    created_at            timestamptz NOT NULL DEFAULT now(),
    updated_at            timestamptz NOT NULL DEFAULT now(),
    created_by            uuid REFERENCES platform.users (id),
    updated_by            uuid REFERENCES platform.users (id),
    CHECK (status = 'provisioning' OR activated_at IS NOT NULL)
);

-- =============================================================================
-- 2b. Modules and access control (configured by the super admin)
--     Reference data (modules, permissions, default roles) is in db/platform_seed.sql.
--     The database stores the configuration and refuses combinations that break
--     business rules; the API checks permissions on every action (FR-45).
-- =============================================================================

-- Product modules: Resident & Flat, Visitor & Gate, Billing …
CREATE TABLE platform.modules (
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

CREATE TABLE platform.module_dependencies (
    module_code     varchar(40) NOT NULL REFERENCES platform.modules (code),
    requires_code   varchar(40) NOT NULL REFERENCES platform.modules (code),
    PRIMARY KEY (module_code, requires_code),
    CHECK (module_code <> requires_code)
);

-- Which modules each apartment has, and their super-admin-level configuration.
-- Disabling a module hides it; its data is kept.
CREATE TABLE platform.society_modules (
    society_id      uuid NOT NULL REFERENCES platform.societies (id),
    module_code     varchar(40) NOT NULL REFERENCES platform.modules (code),
    is_enabled      boolean NOT NULL DEFAULT true,
    config          jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(config) = 'object'),
    enabled_at      timestamptz,
    disabled_at     timestamptz,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES platform.users (id),
    updated_by      uuid REFERENCES platform.users (id),
    PRIMARY KEY (society_id, module_code)
);

-- Every action that can be allowed or refused, e.g. resident_flat.residents.update.
-- "delete" always means deactivate (RULE-07).
-- allowed_base_codes is a guardrail: when set, only roles based on these may hold it.
CREATE TABLE platform.permissions (
    code                varchar(100) PRIMARY KEY,
    module_code         varchar(40) NOT NULL REFERENCES platform.modules (code),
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
CREATE TABLE platform.roles (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    society_id      uuid REFERENCES platform.societies (id),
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
    created_by      uuid REFERENCES platform.users (id),
    updated_by      uuid REFERENCES platform.users (id),
    CHECK ((kind = 'resident') = (base_code IN ('owner', 'tenant', 'family'))),
    -- a resident role keeps its code (owner / tenant / family) so flat roles map onto it
    CHECK (kind = 'staff' OR code = base_code),
    CHECK (NOT is_system OR (society_id IS NULL AND code = base_code))
);
CREATE UNIQUE INDEX roles_code_uq ON platform.roles (society_id, code) NULLS NOT DISTINCT;

CREATE TABLE platform.role_permissions (
    role_id         uuid NOT NULL REFERENCES platform.roles (id),
    permission_code varchar(100) NOT NULL REFERENCES platform.permissions (code),
    scope           text NOT NULL DEFAULT 'all' CHECK (scope IN ('all', 'own_flat', 'self')),
    created_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES platform.users (id),
    PRIMARY KEY (role_id, permission_code)
);
CREATE INDEX role_permissions_permission_idx ON platform.role_permissions (permission_code);

-- Which modules each role sees in an apartment (menus, screens, API endpoints).
--   Layer 1  society_modules         the super admin switches a module on for the apartment
--   Layer 2  society_role_modules    the super admin or the apartment's admin picks which
--                                    roles see it (society-admin roles always see all)
--   Layer 3  role_permissions        what the role may do inside a module it can see
-- Keyed by role code, so an apartment's own version of owner / tenant / family keeps
-- the same module list.
CREATE TABLE platform.society_role_modules (
    society_id      uuid NOT NULL REFERENCES platform.societies (id),
    role_code       varchar(40) NOT NULL,
    module_code     varchar(40) NOT NULL REFERENCES platform.modules (code),
    created_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES platform.users (id),
    PRIMARY KEY (society_id, role_code, module_code)
);
CREATE INDEX society_role_modules_module_idx ON platform.society_role_modules (society_id, module_code);

-- Suggested module lists for the default roles, copied into an apartment when a
-- module is first switched on there. The apartment can change its copy freely.
CREATE TABLE platform.role_module_defaults (
    role_code       varchar(40) NOT NULL CHECK (role_code IN
                        ('accountant', 'security_supervisor', 'guard', 'facility_manager',
                         'owner', 'tenant', 'family')),
    module_code     varchar(40) NOT NULL REFERENCES platform.modules (code),
    PRIMARY KEY (role_code, module_code)
);

-- Which apartments a login may enter, and as what.
--   staff     created by a super admin; role_id says which role
--   resident  maintained automatically from each apartment's residents table; what a
--             resident may do comes from their role in each flat (owner / tenant / family)
CREATE TABLE platform.memberships (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id         uuid NOT NULL REFERENCES platform.users (id),
    society_id      uuid NOT NULL REFERENCES platform.societies (id),
    kind            text NOT NULL CHECK (kind IN ('staff', 'resident')),
    role_id         uuid REFERENCES platform.roles (id),
    is_active       boolean NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES platform.users (id),
    updated_by      uuid REFERENCES platform.users (id),
    CHECK ((kind = 'staff') = (role_id IS NOT NULL))
);
CREATE UNIQUE INDEX memberships_staff_uq    ON platform.memberships (user_id, society_id, role_id) WHERE kind = 'staff';
CREATE UNIQUE INDEX memberships_resident_uq ON platform.memberships (user_id, society_id) WHERE kind = 'resident';
CREATE INDEX memberships_user_idx    ON platform.memberships (user_id) WHERE is_active;
CREATE INDEX memberships_society_idx ON platform.memberships (society_id) WHERE is_active;

-- Profile-level changes for one person: add or remove single permissions on top of their role.
-- Residents can only have permissions removed.
CREATE TABLE platform.membership_permission_overrides (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    membership_id   uuid NOT NULL REFERENCES platform.memberships (id),
    permission_code varchar(100) NOT NULL REFERENCES platform.permissions (code),
    effect          text NOT NULL CHECK (effect IN ('allow', 'deny')),
    scope           text CHECK (scope IN ('all', 'own_flat', 'self')),
    reason          text NOT NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    created_by      uuid REFERENCES platform.users (id),
    UNIQUE (membership_id, permission_code),
    CHECK ((effect = 'allow') = (scope IS NOT NULL))
);

-- Guardrails ------------------------------------------------------------------

-- Modules: core modules stay on; dependencies must be on first, and stay on while used.
CREATE FUNCTION platform.check_society_module() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.is_enabled THEN
        IF EXISTS (SELECT 1 FROM platform.module_dependencies d
                    WHERE d.module_code = NEW.module_code
                      AND NOT EXISTS (SELECT 1 FROM platform.society_modules sm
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
        IF EXISTS (SELECT 1 FROM platform.modules m WHERE m.code = NEW.module_code AND m.is_core) THEN
            RAISE EXCEPTION 'core module % cannot be disabled', NEW.module_code;
        END IF;
        IF EXISTS (SELECT 1 FROM platform.module_dependencies d
                     JOIN platform.society_modules sm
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
    BEFORE INSERT OR UPDATE OF is_enabled ON platform.society_modules
    FOR EACH ROW EXECUTE FUNCTION platform.check_society_module();

-- When a module is first switched on for an apartment, give the default roles their
-- suggested access to it. If the apartment already has a module list for it (the
-- module was switched off and on again), that list is kept.
CREATE FUNCTION platform.apply_role_module_defaults() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT NEW.is_enabled THEN
        RETURN NULL;
    END IF;
    IF TG_OP = 'UPDATE' AND OLD.is_enabled THEN
        RETURN NULL;
    END IF;
    IF EXISTS (SELECT 1 FROM platform.society_role_modules srm
                WHERE srm.society_id = NEW.society_id AND srm.module_code = NEW.module_code) THEN
        RETURN NULL;
    END IF;
    INSERT INTO platform.society_role_modules (society_id, role_code, module_code, created_by)
    SELECT NEW.society_id, d.role_code, d.module_code, NEW.updated_by
      FROM platform.role_module_defaults d
     WHERE d.module_code = NEW.module_code;
    RETURN NULL;
END;
$$;
CREATE TRIGGER society_modules_defaults
    AFTER INSERT OR UPDATE OF is_enabled ON platform.society_modules
    FOR EACH ROW EXECUTE FUNCTION platform.apply_role_module_defaults();

-- Roles: an apartment's own staff role must use a new code. Default codes are reserved,
-- except owner / tenant / family, which an apartment may customise under the same code.
CREATE FUNCTION platform.check_role() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.society_id IS NOT NULL AND NEW.kind = 'staff'
       AND EXISTS (SELECT 1 FROM platform.roles r WHERE r.society_id IS NULL AND r.code = NEW.code) THEN
        RAISE EXCEPTION 'role code % is reserved for the default role; choose another code', NEW.code;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER roles_check
    BEFORE INSERT OR UPDATE OF code, kind, society_id ON platform.roles
    FOR EACH ROW EXECUTE FUNCTION platform.check_role();

-- Module visibility: only modules the apartment has switched on, only roles that exist
-- for the apartment, and never for society-admin roles (they always see everything).
CREATE FUNCTION platform.check_society_role_module() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_base text;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM platform.society_modules sm
                    WHERE sm.society_id = NEW.society_id AND sm.module_code = NEW.module_code
                      AND sm.is_enabled) THEN
        RAISE EXCEPTION 'module % is not switched on for this apartment', NEW.module_code;
    END IF;
    SELECT r.base_code INTO v_base
      FROM platform.roles r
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
    BEFORE INSERT OR UPDATE ON platform.society_role_modules
    FOR EACH ROW EXECUTE FUNCTION platform.check_society_role_module();

-- Role permissions: respect each permission's allowed roles; resident roles never get
-- scope 'all' (residents see only their own flat or themselves).
CREATE FUNCTION platform.check_role_permission() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_kind    text;
    v_base    text;
    v_allowed text[];
    v_reason  text;
BEGIN
    SELECT r.kind, r.base_code INTO v_kind, v_base FROM platform.roles r WHERE r.id = NEW.role_id;
    SELECT p.allowed_base_codes, p.guardrail_reason INTO v_allowed, v_reason
      FROM platform.permissions p WHERE p.code = NEW.permission_code;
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
    BEFORE INSERT OR UPDATE ON platform.role_permissions
    FOR EACH ROW EXECUTE FUNCTION platform.check_role_permission();

-- Memberships: a staff membership needs an active staff role of the same apartment
-- (or a default role).
CREATE FUNCTION platform.check_membership() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_kind    text;
    v_society uuid;
BEGIN
    IF NEW.kind = 'staff' THEN
        SELECT r.kind, r.society_id INTO v_kind, v_society FROM platform.roles r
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
    BEFORE INSERT OR UPDATE OF kind, role_id, society_id ON platform.memberships
    FOR EACH ROW EXECUTE FUNCTION platform.check_membership();

-- Overrides: an added permission obeys the same guardrails as the person's role.
CREATE FUNCTION platform.check_permission_override() RETURNS trigger
LANGUAGE plpgsql AS $$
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
      FROM platform.memberships m LEFT JOIN platform.roles r ON r.id = m.role_id
     WHERE m.id = NEW.membership_id;
    IF v_kind = 'resident' THEN
        RAISE EXCEPTION 'residents can only have permissions removed, not added';
    END IF;
    SELECT p.allowed_base_codes, p.guardrail_reason INTO v_allowed, v_reason
      FROM platform.permissions p WHERE p.code = NEW.permission_code;
    IF v_allowed IS NOT NULL AND NOT (v_base = ANY (v_allowed)) THEN
        RAISE EXCEPTION 'permission % cannot be given to % roles: %', NEW.permission_code, v_base, v_reason;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER permission_overrides_check
    BEFORE INSERT OR UPDATE ON platform.membership_permission_overrides
    FOR EACH ROW EXECUTE FUNCTION platform.check_permission_override();

-- What the API reads ----------------------------------------------------------

-- The roles that apply in each active apartment: its own roles, plus every default role
-- it hasn't replaced with its own version.
CREATE VIEW platform.v_society_roles AS
SELECT s.id AS society_id, r.id AS role_id, r.code AS role_code, r.kind, r.base_code
  FROM platform.societies s
  JOIN platform.roles r
    ON r.is_active
   AND (r.society_id = s.id
        OR (r.society_id IS NULL
            AND NOT EXISTS (SELECT 1 FROM platform.roles o
                             WHERE o.society_id = s.id AND o.code = r.code)))
 WHERE s.status = 'active';

-- Modules each role sees in each apartment: switched on for the apartment AND
-- (a society-admin role OR assigned to the role).
CREATE VIEW platform.v_role_modules AS
SELECT sr.society_id, sr.role_code, sr.kind, sm.module_code
  FROM platform.v_society_roles sr
  JOIN platform.society_modules sm ON sm.society_id = sr.society_id AND sm.is_enabled
 WHERE sr.base_code = 'society_admin'
    OR EXISTS (SELECT 1 FROM platform.society_role_modules srm
                WHERE srm.society_id = sr.society_id
                  AND srm.role_code = sr.role_code
                  AND srm.module_code = sm.module_code);

-- Menu for a staff login: the modules their role sees in that apartment
CREATE VIEW platform.v_staff_modules AS
SELECT m.id AS membership_id, m.user_id, m.society_id, vm.module_code
  FROM platform.memberships m
  JOIN platform.roles r          ON r.id = m.role_id AND r.is_active
  JOIN platform.v_role_modules vm ON vm.society_id = m.society_id AND vm.role_code = r.code
 WHERE m.kind = 'staff' AND m.is_active;

-- Staff: role permissions + added permissions − removed permissions, only inside
-- modules the role can see. If a permission appears with two scopes, the API uses
-- the wider one.
CREATE VIEW platform.v_staff_permissions AS
WITH staff AS (
    SELECT m.id AS membership_id, m.user_id, m.society_id, r.id AS role_id, r.code AS role_code
      FROM platform.memberships m
      JOIN platform.roles r ON r.id = m.role_id AND r.is_active
     WHERE m.kind = 'staff' AND m.is_active
), granted AS (
    SELECT st.membership_id, st.user_id, st.society_id, st.role_code, rp.permission_code, rp.scope
      FROM staff st
      JOIN platform.role_permissions rp ON rp.role_id = st.role_id
    UNION
    SELECT st.membership_id, st.user_id, st.society_id, st.role_code, o.permission_code, o.scope
      FROM staff st
      JOIN platform.membership_permission_overrides o
        ON o.membership_id = st.membership_id AND o.effect = 'allow'
)
SELECT g.membership_id, g.user_id, g.society_id, p.module_code, g.permission_code, g.scope
  FROM granted g
  JOIN platform.permissions p     ON p.code = g.permission_code
  JOIN platform.v_role_modules vm ON vm.society_id = g.society_id
                                 AND vm.role_code = g.role_code
                                 AND vm.module_code = p.module_code
 WHERE NOT EXISTS (SELECT 1 FROM platform.membership_permission_overrides d
                    WHERE d.membership_id = g.membership_id
                      AND d.permission_code = g.permission_code
                      AND d.effect = 'deny');

-- Residents: permissions of owner / tenant / family in each apartment, only inside
-- modules that role can see. The API combines this with the person's role in the flat
-- being accessed, and with any 'deny' overrides.
CREATE VIEW platform.v_resident_role_permissions AS
SELECT sr.society_id, sr.role_code, p.module_code, rp.permission_code, rp.scope
  FROM platform.v_society_roles sr
  JOIN platform.role_permissions rp ON rp.role_id = sr.role_id
  JOIN platform.permissions p       ON p.code = rp.permission_code
  JOIN platform.v_role_modules vm   ON vm.society_id = sr.society_id
                                   AND vm.role_code = sr.role_code
                                   AND vm.module_code = p.module_code
 WHERE sr.kind = 'resident';

-- Tenant migrations applied to each apartment schema
CREATE TABLE platform.tenant_migrations (
    society_id      uuid NOT NULL REFERENCES platform.societies (id),
    version         integer NOT NULL CHECK (version >= 1),
    applied_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (society_id, version)
);

-- Headline numbers per apartment per day, for the super admin dashboard. Copied each
-- night from every apartment's daily_metrics (Reports & Analytics), so the platform
-- never has to query hundreds of schemas live (DB.md §11).
CREATE TABLE platform.society_daily_metrics (
    society_id      uuid NOT NULL REFERENCES platform.societies (id),
    metric_date     date NOT NULL,
    metric_code     varchar(60) NOT NULL,
    value           numeric(16,2) NOT NULL,
    copied_at       timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (society_id, metric_date, metric_code)
);
CREATE INDEX society_daily_metrics_code_idx ON platform.society_daily_metrics (metric_code, metric_date DESC);


-- =============================================================================
-- 3. Platform audit log (apartment-level changes go to each apartment's audit_logs)
-- =============================================================================

CREATE TABLE platform.audit_logs (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    society_id      uuid REFERENCES platform.societies (id),
    entity          varchar(50) NOT NULL,           -- 'society', 'user', 'membership', 'plan'
    entity_id       uuid NOT NULL,
    action          text NOT NULL CHECK (action IN (
                        'create', 'update', 'provision', 'suspend', 'reactivate', 'close',
                        'grant_role', 'revoke_role', 'grant_super_admin', 'revoke_super_admin',
                        'disable_login', 'enable_login', 'anonymise',
                        'enable_module', 'disable_module', 'update_module_config',
                        'create_role', 'update_role', 'grant_permission', 'revoke_permission',
                        'add_override', 'remove_override', 'show_module', 'hide_module')),
    actor_user_id   uuid REFERENCES platform.users (id),
    old_value       jsonb,
    new_value       jsonb,
    ip_address      inet,
    user_agent      text,
    created_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX platform_audit_entity_idx ON platform.audit_logs (entity, entity_id, created_at DESC);
CREATE INDEX platform_audit_society_idx ON platform.audit_logs (society_id, created_at DESC);

CREATE TRIGGER audit_logs_no_change
    BEFORE UPDATE OR DELETE ON platform.audit_logs
    FOR EACH ROW EXECUTE FUNCTION platform.audit_append_only();


-- =============================================================================
-- 4. Keep resident memberships in step with each apartment's residents table.
--    Fired by a trigger in every apartment schema. Runs as the owner so the
--    apartment role needs no write access to platform tables.
-- =============================================================================

CREATE FUNCTION platform.sync_resident_membership() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    v_society uuid;
BEGIN
    SELECT s.id INTO v_society FROM platform.societies s WHERE s.schema_name = TG_TABLE_SCHEMA;
    IF v_society IS NULL THEN
        RAISE EXCEPTION 'schema % is not a registered apartment', TG_TABLE_SCHEMA;
    END IF;

    IF TG_OP = 'UPDATE' AND OLD.user_id IS NOT NULL AND OLD.user_id IS DISTINCT FROM NEW.user_id THEN
        UPDATE platform.memberships m
           SET is_active = false
         WHERE m.user_id = OLD.user_id AND m.society_id = v_society AND m.kind = 'resident';
    END IF;

    IF NEW.user_id IS NOT NULL THEN
        INSERT INTO platform.memberships (user_id, society_id, kind, is_active)
        VALUES (NEW.user_id, v_society, 'resident', NEW.status = 'active')
        ON CONFLICT (user_id, society_id) WHERE kind = 'resident'
        DO UPDATE SET is_active = EXCLUDED.is_active;
    END IF;
    RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION platform.sync_resident_membership() FROM PUBLIC;


-- =============================================================================
-- 5. Provisioning helpers, called by db/provision_apartment.sql (owner role only)
-- =============================================================================

-- Step 1: check the apartment row, create its schema and its database role.
CREATE FUNCTION platform.prepare_apartment_schema(p_schema text) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE
    v_role text := p_schema || '_rw';
BEGIN
    IF NOT EXISTS (SELECT 1 FROM platform.societies
                    WHERE schema_name = p_schema AND status = 'provisioning') THEN
        RAISE EXCEPTION 'no apartment waiting for provisioning with schema_name %', p_schema;
    END IF;
    EXECUTE format('CREATE SCHEMA %I', p_schema);
    EXECUTE format('CREATE ROLE %I NOLOGIN IN ROLE smartgate_tenant', v_role);
    EXECUTE format('GRANT %I TO smartgate_api', v_role);
    EXECUTE format('GRANT USAGE ON SCHEMA %I TO %I', p_schema, v_role);
END;
$$;

-- Step 3 (after the tenant schema file has run): grant table access and mark active.
-- No DELETE is granted on apartment tables: records with history are never deleted (RULE-07).
CREATE FUNCTION platform.finish_apartment_schema(p_schema text, p_version integer) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE
    v_role    text := p_schema || '_rw';
    v_society uuid;
BEGIN
    EXECUTE format('GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA %I TO %I', p_schema, v_role);
    EXECUTE format('GRANT USAGE ON ALL SEQUENCES IN SCHEMA %I TO %I', p_schema, v_role);
    EXECUTE format('REVOKE UPDATE ON %I.audit_logs FROM %I', p_schema, v_role);

    UPDATE platform.societies
       SET status = 'active', schema_version = p_version, activated_at = now()
     WHERE schema_name = p_schema
    RETURNING id INTO v_society;

    INSERT INTO platform.tenant_migrations (society_id, version)
    SELECT v_society, v FROM generate_series(1, p_version) AS v;

    -- Core modules are switched on for every new apartment; others are enabled by the super admin
    INSERT INTO platform.society_modules (society_id, module_code, is_enabled, config)
    SELECT v_society, m.code, true, m.default_config
      FROM platform.modules m
     WHERE m.is_core AND m.is_active
    ON CONFLICT (society_id, module_code) DO NOTHING;
END;
$$;

REVOKE ALL ON FUNCTION platform.prepare_apartment_schema(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION platform.finish_apartment_schema(text, integer) FROM PUBLIC;


-- =============================================================================
-- 6. updated_at triggers and grants
-- =============================================================================

DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['users', 'plans', 'societies', 'memberships',
                             'modules', 'society_modules', 'roles'] LOOP
        EXECUTE format(
            'CREATE TRIGGER %I BEFORE UPDATE ON platform.%I
                 FOR EACH ROW EXECUTE FUNCTION platform.set_updated_at()',
            t || '_updated_at', t);
    END LOOP;
END;
$$;

-- The API: read and write platform tables, never delete (except short-lived auth rows)
GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA platform TO smartgate_api;
GRANT DELETE ON platform.otp_challenges, platform.user_devices TO smartgate_api;
-- Taking a permission away removes its row; the platform audit log keeps the history
GRANT DELETE ON platform.role_permissions, platform.membership_permission_overrides,
                platform.society_role_modules TO smartgate_api;
REVOKE UPDATE ON platform.audit_logs FROM smartgate_api;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA platform TO smartgate_api;

-- Every apartment role may read names and photos of users (for "created by", directory)
GRANT SELECT (id, full_name, photo_url) ON platform.users TO smartgate_tenant;

COMMIT;
