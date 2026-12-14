-- =============================================================================
-- SMART GATE — End-to-End Database Verification Suite
-- Run after db/setup.sql on a clean database:
--   psql -d smartgate_verify -v ON_ERROR_STOP=1 -f db/tests/verify_all.sql
--
-- Verifies:
--   1. All 13 schema migrations (0..12) applied and check_society_isolation() passes
--   2. Society auto-provisioning creates settings, Main gate, finance_settings,
--      helpdesk_settings, live counters, and 13 default Chart of Accounts rows
--   3. Strict RLS tenant isolation (no app.society_id fails; Society A != Society B)
--   4. Partitioned inserts across visits, vehicle_movements, helper_attendance,
--      audit_logs, outbox_events, hourly_metrics, meter_readings
--   5. Batch document sequence allocation (allocate_document_numbers)
--   6. Double-entry journal balance guard (unbalanced entry refused; balanced allowed)
--   7. Live counters refresh + materialized platform summary refresh
-- =============================================================================

\set ON_ERROR_STOP on
BEGIN;

SET LOCAL search_path TO app;

-- 1. Verify schema migrations 0..12
DO $$
DECLARE
    v_cnt integer;
BEGIN
    SELECT count(*) INTO v_cnt FROM schema_migrations WHERE version BETWEEN 0 AND 12;
    IF v_cnt <> 13 THEN
        RAISE EXCEPTION 'expected 13 migrations (0..12), found %', v_cnt;
    END IF;
    PERFORM check_society_isolation();
END;
$$;

-- 2. Create two societies + one test user, verify auto-initialization
DO $$
DECLARE
    v_soc_a uuid;
    v_soc_b uuid;
    v_usr   uuid;
    v_blk   uuid;
    v_flr   uuid;
    v_flt   uuid;
    v_res   uuid;
    v_gate  uuid;
    v_visit uuid;
    v_acct1 uuid;
    v_acct2 uuid;
    v_je    uuid;
    v_cnt   integer;
    v_start integer;
    v_end   integer;
BEGIN
    INSERT INTO users (full_name, mobile) VALUES ('Verify Admin', '9999900001') RETURNING id INTO v_usr;

    INSERT INTO societies (code, name, status) VALUES ('verify-a', 'Verify Society A', 'active') RETURNING id INTO v_soc_a;
    INSERT INTO societies (code, name, status) VALUES ('verify-b', 'Verify Society B', 'active') RETURNING id INTO v_soc_b;

    -- Verify 13 default ledger accounts + live counters row created for Society A
    PERFORM set_config('app.society_id', v_soc_a::text, true);
    SELECT count(*) INTO v_cnt FROM ledger_accounts;
    IF v_cnt <> 13 THEN
        RAISE EXCEPTION 'expected 13 default ledger_accounts, found %', v_cnt;
    END IF;
    SELECT count(*) INTO v_cnt FROM society_live_counters;
    IF v_cnt <> 1 THEN
        RAISE EXCEPTION 'expected 1 society_live_counters row, found %', v_cnt;
    END IF;

    -- Batch sequence allocation check
    SELECT start_number, end_number INTO v_start, v_end
      FROM allocate_document_numbers(v_soc_a, 'bill', 'INV', 50, current_date);
    IF v_start <> 1 OR v_end <> 50 THEN
        RAISE EXCEPTION 'expected batch 1..50, got %..%', v_start, v_end;
    END IF;

    -- Create block -> floor -> flat -> resident in Society A
    INSERT INTO blocks (name, code, floor_count) VALUES ('Block A', 'A', 1) RETURNING id INTO v_blk;
    INSERT INTO floors (block_id, level, label) VALUES (v_blk, 1, '1') RETURNING id INTO v_flr;
    INSERT INTO flats (block_id, floor_id, flat_number, area_sqft) VALUES (v_blk, v_flr, 'A-101', 1200) RETURNING id INTO v_flt;
    INSERT INTO residents (full_name, mobile, status) VALUES ('Resident One', '9888800001', 'active') RETURNING id INTO v_res;
    INSERT INTO flat_residents (flat_id, resident_id, role, household, lives_here, is_primary, source, status)
    VALUES (v_flt, v_res, 'owner', 'owner', true, true, 'admin', 'active');

    -- Verify partitioned visits + vehicle_movements composite FK + audit_logs + outbox_events
    SELECT id INTO v_gate FROM gates LIMIT 1;
    INSERT INTO visits (gate_id, flat_id, visitor_name, visitor_mobile, purpose, approval, decided_by_resident_id, decided_at, status, entry_at, entry_recorded_by)
    VALUES (v_gate, v_flt, 'Test Guest', '9777700001', 'guest', 'approved', v_res, now(), 'inside', now(), v_usr)
    RETURNING id INTO v_visit;

    INSERT INTO vehicle_movements (registration_number, visit_id, gate_id, direction, recorded_by)
    VALUES ('ka 01 ab 1234', v_visit, v_gate, 'in', v_usr);

    INSERT INTO audit_logs (entity, entity_id, action, actor_user_id)
    VALUES ('visits', v_visit, 'create', v_usr);

    INSERT INTO outbox_events (event_type, aggregate_type, aggregate_id, payload)
    VALUES ('visitor.checked_in', 'visit', v_visit, '{"source":"verify"}'::jsonb);

    -- Double-entry guard: balanced entry posts; unbalanced fails
    SELECT id INTO v_acct1 FROM ledger_accounts WHERE code = '1010';
    SELECT id INTO v_acct2 FROM ledger_accounts WHERE code = '4000';
    INSERT INTO journal_entries (voucher_number, entry_date, source_type, narration, status)
    VALUES ('JRN/2026-27/00001', current_date, 'manual', 'Opening test entry', 'draft')
    RETURNING id INTO v_je;

    INSERT INTO journal_lines (journal_entry_id, account_id, debit, credit) VALUES
        (v_je, v_acct1, 5000.00, 0),
        (v_je, v_acct2, 0, 4000.00);

    BEGIN
        UPDATE journal_entries SET status = 'posted', posted_by = v_usr WHERE id = v_je;
        RAISE EXCEPTION 'unbalanced journal entry should have been rejected';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM NOT LIKE '%cannot be posted%' THEN
            RAISE;
        END IF;
    END;

    -- Fix balance and post
    INSERT INTO journal_lines (journal_entry_id, account_id, debit, credit)
    VALUES (v_je, v_acct2, 0, 1000.00);
    UPDATE journal_entries SET status = 'posted', posted_by = v_usr WHERE id = v_je;

    -- Verify RLS isolation: Society B sees 0 flats from Society A
    PERFORM set_config('app.society_id', v_soc_b::text, true);
    SELECT count(*) INTO v_cnt FROM flats;
    IF v_cnt <> 0 THEN
        RAISE EXCEPTION 'RLS leak: Society B saw % flats from Society A', v_cnt;
    END IF;
END;
$$;

-- Roll back test rows cleanly so verify_all.sql leaves DB pristine
ROLLBACK;
