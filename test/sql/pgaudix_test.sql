-- pgaudix regression tests

-- Setup
CREATE EXTENSION pgaudix;

-- ============================================================
-- Test 1: Enable auditing
-- ============================================================
CREATE TABLE public.test_orders (
    id      serial PRIMARY KEY,
    amount  numeric(10,2),
    status  text
);

SELECT pgaudix.enable('public.test_orders');

-- Verify audit table exists
SELECT column_name, data_type
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_orders_audit'
ORDER BY ordinal_position;

-- Verify registration
SELECT source_schema, source_table, audit_table
FROM pgaudix.status();

-- ============================================================
-- Test 2: INSERT audit
-- ============================================================
INSERT INTO public.test_orders (amount, status) VALUES (100.50, 'pending');

SELECT audit_operation, audit_user = session_user AS correct_user, id, amount, status
FROM public.test_orders_audit
ORDER BY audit_id;

-- ============================================================
-- Test 3: UPDATE audit (single row with new values)
-- ============================================================
UPDATE public.test_orders SET status = 'shipped', amount = 105.00 WHERE id = 1;

SELECT audit_operation, id, amount, status
FROM public.test_orders_audit
ORDER BY audit_id;

-- ============================================================
-- Test 4: DELETE audit
-- ============================================================
DELETE FROM public.test_orders WHERE id = 1;

SELECT audit_operation, id, amount, status
FROM public.test_orders_audit
ORDER BY audit_id;

-- ============================================================
-- Test 5: DDL sync - ADD COLUMN
-- ============================================================
ALTER TABLE public.test_orders ADD COLUMN notes text;

-- Verify the audit table also has the new column
SELECT column_name, data_type
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_orders_audit'
  AND column_name = 'notes';

-- Test that new column is audited
INSERT INTO public.test_orders (amount, status, notes) VALUES (200.00, 'new', 'test note');

SELECT audit_operation, amount, status, notes
FROM public.test_orders_audit
WHERE audit_id = (SELECT max(audit_id) FROM public.test_orders_audit);

-- ============================================================
-- Test 6: DDL sync - RENAME COLUMN
-- ============================================================
ALTER TABLE public.test_orders RENAME COLUMN notes TO description;

SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_orders_audit'
  AND column_name = 'description';

-- ============================================================
-- Test 7: DDL sync - ALTER COLUMN TYPE
-- ============================================================
ALTER TABLE public.test_orders ALTER COLUMN amount TYPE numeric(12,4);

SELECT column_name, numeric_precision, numeric_scale
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_orders_audit'
  AND column_name = 'amount';

-- ============================================================
-- Test 8: DDL sync - DROP COLUMN
-- ============================================================
ALTER TABLE public.test_orders DROP COLUMN description;

SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_orders_audit'
  AND column_name = 'description';

-- ============================================================
-- Test 9: Disable auditing (keep data)
-- ============================================================
SELECT pgaudix.disable('public.test_orders');

-- DML trigger should be gone
SELECT count(*) FROM pg_trigger
WHERE tgname = 'pgaudix_audit_trigger'
  AND tgrelid = 'public.test_orders'::regclass;

-- TRUNCATE trigger should be gone
SELECT count(*) FROM pg_trigger
WHERE tgname = 'pgaudix_truncate_trigger'
  AND tgrelid = 'public.test_orders'::regclass;

-- Audit table should still exist
SELECT count(*) FROM information_schema.tables
WHERE table_schema = 'public' AND table_name = 'test_orders_audit';

-- ============================================================
-- Test 10: Disable with drop_data
-- ============================================================
DROP TABLE IF EXISTS public.test_orders_audit;
SELECT pgaudix.enable('public.test_orders');
SELECT pgaudix.disable('public.test_orders', drop_data := true);

-- Audit table should be gone
SELECT count(*) FROM information_schema.tables
WHERE table_schema = 'public' AND table_name = 'test_orders_audit';

-- ============================================================
-- Test 11: SECURITY DEFINER search_path (H1)
-- ============================================================
SELECT proname, proconfig
FROM pg_proc p
JOIN pg_namespace n ON p.pronamespace = n.oid
WHERE n.nspname = 'pgaudix'
  AND p.proname IN ('enable', 'disable', 'set_ignore_columns', 'ddl_sync', 'truncate_trigger', 'audit_trigger')
  AND proconfig::text LIKE '%search_path%'
ORDER BY proname;

-- ============================================================
-- Test 12: Duplicate enable() is rejected (H3)
-- ============================================================
SELECT pgaudix.enable('public.test_orders');

-- Try enabling again — should fail
DO $$
BEGIN
    PERFORM pgaudix.enable('public.test_orders');
    RAISE NOTICE 'ERROR: duplicate enable should have failed';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: duplicate enable rejected: %', SQLERRM;
END;
$$;

-- ============================================================
-- Test 13: TRUNCATE audit (M1)
-- ============================================================
INSERT INTO public.test_orders (amount, status) VALUES (300.00, 'active');
INSERT INTO public.test_orders (amount, status) VALUES (400.00, 'active');
TRUNCATE public.test_orders;

-- Should have I, I, and T rows
SELECT audit_operation, id, amount, status
FROM public.test_orders_audit
ORDER BY audit_id;

-- ============================================================
-- Test 14: Audit table permissions (M2)
-- ============================================================
-- Create a test role
CREATE ROLE pgaudix_test_user LOGIN;
GRANT USAGE ON SCHEMA public TO pgaudix_test_user;
GRANT ALL ON public.test_orders TO pgaudix_test_user;
GRANT USAGE ON SEQUENCE public.test_orders_id_seq TO pgaudix_test_user;
GRANT SELECT ON public.test_orders_audit TO pgaudix_test_user;

-- Test that direct INSERT to audit table is denied
SET ROLE pgaudix_test_user;
DO $$
BEGIN
    EXECUTE 'INSERT INTO public.test_orders_audit (audit_operation) VALUES (''X'')';
    RAISE NOTICE 'ERROR: direct audit INSERT should have been denied';
EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'OK: direct audit INSERT denied';
END;
$$;

-- Test that DML on source table still works (trigger has SECURITY DEFINER)
INSERT INTO public.test_orders (amount, status) VALUES (500.00, 'test');

RESET ROLE;

-- Verify the audit row was created by the trigger (audit_user = session_user)
SELECT audit_operation, audit_user = session_user AS correct_user, amount, status
FROM public.test_orders_audit
WHERE audit_id = (SELECT max(audit_id) FROM public.test_orders_audit);

-- Cleanup test role
REVOKE ALL ON public.test_orders FROM pgaudix_test_user;
REVOKE ALL ON SEQUENCE public.test_orders_id_seq FROM pgaudix_test_user;
REVOKE ALL ON public.test_orders_audit FROM pgaudix_test_user;
REVOKE USAGE ON SCHEMA public FROM pgaudix_test_user;
DROP ROLE pgaudix_test_user;

-- ============================================================
-- Test 15: RENAME TABLE renames audit table too (H2)
-- ============================================================
-- Clear audit data for clean test
TRUNCATE public.test_orders_audit;

ALTER TABLE public.test_orders RENAME TO test_orders_renamed;

-- Verify both source and audit table names were updated
SELECT source_table, audit_table
FROM pgaudix.status();

-- Old audit table should no longer exist
SELECT count(*) FROM information_schema.tables
WHERE table_schema = 'public' AND table_name = 'test_orders_audit';

-- New audit table should exist
SELECT count(*) FROM information_schema.tables
WHERE table_schema = 'public' AND table_name = 'test_orders_renamed_audit';

-- DML on renamed table should go to the new audit table
INSERT INTO public.test_orders_renamed (amount, status) VALUES (600.00, 'renamed');

SELECT audit_operation, amount, status
FROM public.test_orders_renamed_audit
WHERE audit_id = (SELECT max(audit_id) FROM public.test_orders_renamed_audit);

-- DDL sync should still work on the renamed audit table
ALTER TABLE public.test_orders_renamed ADD COLUMN extra text;

SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_orders_renamed_audit'
  AND column_name = 'extra';

-- TRUNCATE trigger should also work after rename
TRUNCATE public.test_orders_renamed;

SELECT audit_operation
FROM public.test_orders_renamed_audit
WHERE audit_id = (SELECT max(audit_id) FROM public.test_orders_renamed_audit);

-- Rename back for cleanup
ALTER TABLE public.test_orders_renamed RENAME TO test_orders;
ALTER TABLE public.test_orders DROP COLUMN extra;

-- ============================================================
-- Test 16: SPI error handling - audit failure aborts DML (C1)
-- ============================================================
-- Force an audit column mismatch by dropping a column from audit table directly
-- (Disable DDL sync guard temporarily)
SELECT pgaudix.disable('public.test_orders', drop_data := true);
SELECT pgaudix.enable('public.test_orders');
TRUNCATE public.test_orders_audit;

-- Drop a column from audit table to cause a mismatch
-- The ddl_sync will fire and warn, but the DROP proceeds
ALTER TABLE public.test_orders_audit DROP COLUMN status;

-- Now INSERT should fail because the trigger tries to write to a missing column
DO $$
BEGIN
    INSERT INTO public.test_orders (amount, status) VALUES (999.99, 'should_fail');
    RAISE NOTICE 'ERROR: INSERT should have failed due to audit column mismatch';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: INSERT aborted due to audit failure: %', SQLERRM;
END;
$$;

-- Verify no row was inserted into the source table
SELECT count(*) FROM public.test_orders WHERE amount = 999.99;

-- ============================================================
-- Test 17: NULL values in INSERT and UPDATE
-- ============================================================
SELECT pgaudix.disable('public.test_orders', drop_data := true);
SELECT pgaudix.enable('public.test_orders');

INSERT INTO public.test_orders (amount, status) VALUES (NULL, NULL);

SELECT audit_operation, id, amount, status
FROM public.test_orders_audit
ORDER BY audit_id;

UPDATE public.test_orders SET amount = 50.00 WHERE amount IS NULL;

SELECT audit_operation, id, amount, status
FROM public.test_orders_audit
ORDER BY audit_id;

-- ============================================================
-- Test 18: Multi-row UPDATE and DELETE
-- ============================================================
TRUNCATE public.test_orders_audit;
DELETE FROM public.test_orders;
INSERT INTO public.test_orders (amount, status) VALUES (10.00, 'a');
INSERT INTO public.test_orders (amount, status) VALUES (20.00, 'a');
INSERT INTO public.test_orders (amount, status) VALUES (30.00, 'a');
TRUNCATE public.test_orders_audit;

-- UPDATE all 3 rows — should produce 3 audit rows
UPDATE public.test_orders SET status = 'b';

SELECT count(*) AS update_audit_rows
FROM public.test_orders_audit
WHERE audit_operation = 'U';

-- DELETE all 3 rows — should produce 3 audit rows
DELETE FROM public.test_orders;

SELECT count(*) AS delete_audit_rows
FROM public.test_orders_audit
WHERE audit_operation = 'D';

-- ============================================================
-- Test 19: Non-public schema
-- ============================================================
CREATE SCHEMA test_schema;
CREATE TABLE test_schema.items (
    id serial PRIMARY KEY,
    name text
);

SELECT pgaudix.enable('test_schema.items');

INSERT INTO test_schema.items (name) VALUES ('widget');

SELECT audit_operation, audit_user = session_user AS correct_user, id, name
FROM test_schema.items_audit
ORDER BY audit_id;

-- DDL sync in non-public schema
ALTER TABLE test_schema.items ADD COLUMN price numeric;

SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'test_schema' AND table_name = 'items_audit'
  AND column_name = 'price';

SELECT pgaudix.disable('test_schema.items', drop_data := true);
DROP TABLE test_schema.items;
DROP SCHEMA test_schema;

-- ============================================================
-- Test 20: Transaction rollback — no audit rows
-- ============================================================
TRUNCATE public.test_orders_audit;

BEGIN;
    INSERT INTO public.test_orders (amount, status) VALUES (777.00, 'will_rollback');
ROLLBACK;

-- No audit row should exist for the rolled-back INSERT
SELECT count(*) FROM public.test_orders_audit;

-- ============================================================
-- Test 21: Same audit_txid within a transaction
-- ============================================================
BEGIN;
    INSERT INTO public.test_orders (amount, status) VALUES (1.00, 'tx1');
    INSERT INTO public.test_orders (amount, status) VALUES (2.00, 'tx2');
    UPDATE public.test_orders SET status = 'tx_updated' WHERE amount = 1.00;
COMMIT;

-- All 3 audit rows in the same transaction should share the same txid
SELECT count(DISTINCT audit_txid) AS distinct_txids
FROM public.test_orders_audit;

-- ============================================================
-- Test 22: Disable then re-enable
-- ============================================================
-- Disable but keep audit data
SELECT pgaudix.disable('public.test_orders');

-- Audit table should still have data
SELECT count(*) > 0 AS has_data FROM public.test_orders_audit;

-- DML after disable should NOT produce audit rows
INSERT INTO public.test_orders (amount, status) VALUES (999.00, 'no_audit');
SELECT count(*) AS rows_after_disable
FROM public.test_orders_audit
WHERE status = 'no_audit';

-- Drop stale audit table and re-enable
DROP TABLE public.test_orders_audit;
SELECT pgaudix.enable('public.test_orders');

-- DML after re-enable should work
INSERT INTO public.test_orders (amount, status) VALUES (888.00, 're_enabled');

SELECT audit_operation, amount, status
FROM public.test_orders_audit
WHERE audit_id = (SELECT max(audit_id) FROM public.test_orders_audit);

-- ============================================================
-- Test 23: Multiple DDL changes in one ALTER
-- ============================================================
ALTER TABLE public.test_orders ADD COLUMN col_a text, ADD COLUMN col_b int;

SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_orders_audit'
  AND column_name IN ('col_a', 'col_b')
ORDER BY column_name;

ALTER TABLE public.test_orders DROP COLUMN col_a, DROP COLUMN col_b;

SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_orders_audit'
  AND column_name IN ('col_a', 'col_b')
ORDER BY column_name;

-- ============================================================
-- Test 24: Source column with audit_ prefix
-- ============================================================
ALTER TABLE public.test_orders ADD COLUMN audit_notes text;

-- Verify both the metadata audit_ columns and the mirrored audit_notes exist
SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_orders_audit'
  AND column_name LIKE 'audit_%'
ORDER BY ordinal_position;

INSERT INTO public.test_orders (amount, status, audit_notes)
VALUES (42.00, 'noted', 'user note');

SELECT audit_operation, amount, status, audit_notes
FROM public.test_orders_audit
WHERE audit_id = (SELECT max(audit_id) FROM public.test_orders_audit);

ALTER TABLE public.test_orders DROP COLUMN audit_notes;

-- ============================================================
-- Test 25: Enable on non-existent table
-- ============================================================
DO $$
BEGIN
    PERFORM pgaudix.enable('public.no_such_table');
    RAISE NOTICE 'ERROR: should have failed for non-existent table';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: enable on non-existent table failed: %', SQLERRM;
END;
$$;

-- ============================================================
-- Test 26: Disable on non-monitored table
-- ============================================================
CREATE TABLE public.unmonitored (id int);

DO $$
BEGIN
    PERFORM pgaudix.disable('public.unmonitored');
    RAISE NOTICE 'ERROR: should have failed for non-monitored table';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: disable on non-monitored table failed: %', SQLERRM;
END;
$$;

DROP TABLE public.unmonitored;

-- ============================================================
-- Test 27: Attnum gap alignment (enable on table with dropped columns)
-- ============================================================
-- Cleanup from previous tests
SELECT pgaudix.disable('public.test_orders', drop_data := true);
DROP TABLE public.test_orders;

-- Create table with attnum gaps: add columns then drop them
CREATE TABLE public.test_gaps (
    id      serial PRIMARY KEY,   -- attnum 1
    col_a   text,                 -- attnum 2
    col_b   text,                 -- attnum 3
    col_c   text                  -- attnum 4
);
ALTER TABLE public.test_gaps DROP COLUMN col_b;  -- gap at attnum 3

-- Enable auditing on table with gap
SELECT pgaudix.enable('public.test_gaps');

-- Verify audit table has only non-dropped columns (not col_b)
SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_gaps_audit'
  AND column_name NOT LIKE 'audit_%'
ORDER BY ordinal_position;

-- DML should work with gaps
INSERT INTO public.test_gaps (col_a, col_c) VALUES ('a1', 'c1');
UPDATE public.test_gaps SET col_a = 'a2' WHERE col_a = 'a1';
DELETE FROM public.test_gaps WHERE col_a = 'a2';

SELECT audit_operation, id, col_a, col_c
FROM public.test_gaps_audit
ORDER BY audit_id;

-- DDL sync should work with gaps: ADD COLUMN
ALTER TABLE public.test_gaps ADD COLUMN col_d text;

SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_gaps_audit'
  AND column_name = 'col_d';

-- DDL sync: RENAME COLUMN
ALTER TABLE public.test_gaps RENAME COLUMN col_d TO col_d_renamed;

SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_gaps_audit'
  AND column_name = 'col_d_renamed';

-- DDL sync: ALTER COLUMN TYPE
ALTER TABLE public.test_gaps ALTER COLUMN col_c TYPE varchar(100);

SELECT column_name, data_type, character_maximum_length
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_gaps_audit'
  AND column_name = 'col_c';

-- DDL sync: DROP COLUMN
ALTER TABLE public.test_gaps DROP COLUMN col_d_renamed;

SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_gaps_audit'
  AND column_name = 'col_d_renamed';

-- Multiple non-contiguous gaps: drop another column and add new ones
ALTER TABLE public.test_gaps DROP COLUMN col_a;  -- gap at attnums 2 and 3

ALTER TABLE public.test_gaps ADD COLUMN col_e text;
ALTER TABLE public.test_gaps ADD COLUMN col_f text;

SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_gaps_audit'
  AND column_name IN ('col_e', 'col_f')
ORDER BY column_name;

-- Full DML cycle after multiple gaps
INSERT INTO public.test_gaps (col_c, col_e, col_f) VALUES ('cc', 'ee', 'ff');

SELECT audit_operation, col_c, col_e, col_f
FROM public.test_gaps_audit
WHERE audit_id = (SELECT max(audit_id) FROM public.test_gaps_audit);

-- Cleanup test_gaps
SELECT pgaudix.disable('public.test_gaps', drop_data := true);
DROP TABLE public.test_gaps;

-- ============================================================
-- Test 28: A6 — REVOKE includes TRUNCATE
-- ============================================================
-- The enable() function must REVOKE TRUNCATE in addition to INSERT/UPDATE/DELETE
-- so a future GRANT TRUNCATE TO PUBLIC is reset on re-enable.
SELECT prosrc LIKE '%REVOKE INSERT, UPDATE, DELETE, TRUNCATE%' AS revoke_includes_truncate
FROM pg_proc
WHERE proname = 'enable' AND pronamespace = 'pgaudix'::regnamespace AND pronargs = 3;

-- ============================================================
-- Test 29: A4 — v_offset NULL is detected and reported
-- ============================================================
CREATE TABLE public.test_a4 (id int, v text);
SELECT pgaudix.enable('public.test_a4');

-- Manually drop audit_app_user_ip (the last metadata column, which defines the
-- offset) to force v_offset = NULL on next ddl_sync
ALTER TABLE public.test_a4_audit DROP COLUMN audit_app_user_ip;

DO $$
BEGIN
    ALTER TABLE public.test_a4 ADD COLUMN x int;
    RAISE NOTICE 'ERROR: ALTER should have failed (v_offset NULL undetected)';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: % ', SQLERRM;
END;
$$;

-- Cleanup
SELECT pgaudix.disable('public.test_a4', drop_data := true);
DROP TABLE public.test_a4;

-- ============================================================
-- Test 30: A5 — enable() rejects views and materialized views
-- ============================================================
CREATE VIEW public.test_a5_view AS SELECT 1 AS v;

DO $$
BEGIN
    PERFORM pgaudix.enable('public.test_a5_view');
    RAISE NOTICE 'ERROR: enable on view should have been rejected';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: enable on view rejected: %', SQLERRM;
END;
$$;

DROP VIEW public.test_a5_view;

CREATE MATERIALIZED VIEW public.test_a5_mv AS SELECT 1 AS v;

DO $$
BEGIN
    PERFORM pgaudix.enable('public.test_a5_mv');
    RAISE NOTICE 'ERROR: enable on materialized view should have been rejected';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: enable on materialized view rejected: %', SQLERRM;
END;
$$;

DROP MATERIALIZED VIEW public.test_a5_mv;

-- ============================================================
-- Test 31: A1 — enable() rejects names that would overflow NAMEDATALEN
-- ============================================================
-- Source name 58 chars + '_audit' (6) = 64 > 63
CREATE TABLE public.tab_with_a_name_so_long_it_definitely_overflows_namedatalen (id int);

DO $$
BEGIN
    PERFORM pgaudix.enable('public.tab_with_a_name_so_long_it_definitely_overflows_namedatalen');
    RAISE NOTICE 'ERROR: enable on overlong name should have been rejected';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: enable on overlong name rejected: %', SQLERRM;
END;
$$;

DROP TABLE public.tab_with_a_name_so_long_it_definitely_overflows_namedatalen;

-- ============================================================
-- Test 32: M6 — CHECK constraint on audit_operation
-- ============================================================
CREATE TABLE public.test_m6 (id int);
SELECT pgaudix.enable('public.test_m6');

-- As superuser we bypass REVOKE, but CHECK constraint must reject invalid op
DO $$
BEGIN
    EXECUTE 'INSERT INTO public.test_m6_audit (audit_operation) VALUES (''X'')';
    RAISE NOTICE 'ERROR: invalid audit_operation should have been rejected';
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE 'OK: invalid audit_operation rejected by CHECK constraint';
END;
$$;

SELECT pgaudix.disable('public.test_m6', drop_data := true);
DROP TABLE public.test_m6;

-- ============================================================
-- Test 33: A3 — DROP TABLE on source removes monitored_tables row
-- ============================================================
CREATE TABLE public.test_a3 (id int);
SELECT pgaudix.enable('public.test_a3');

-- Drop the source table directly
DROP TABLE public.test_a3;

-- After source DROP, monitored_tables should not have an orphaned row
SELECT count(*) AS orphan_rows
FROM pgaudix.monitored_tables
WHERE source_table = 'test_a3';

-- The audit table is dropped together with its source
SELECT count(*) AS audit_tables_left
FROM pg_catalog.pg_class
WHERE relname = 'test_a3_audit';

-- ============================================================
-- Test 34: A2 — ALTER SCHEMA RENAME keeps audit in sync
-- ============================================================
CREATE SCHEMA test_a2_old;
CREATE TABLE test_a2_old.tab (id int, v text);
SELECT pgaudix.enable('test_a2_old.tab');

-- Rename the schema
ALTER SCHEMA test_a2_old RENAME TO test_a2_new;

-- Now ALTER on the source must still sync the audit table (which lives in the renamed schema)
ALTER TABLE test_a2_new.tab ADD COLUMN x int;

-- The audit table in the new schema should have column x
SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'test_a2_new' AND table_name = 'tab_audit'
  AND column_name = 'x';

-- monitored_tables should reflect the new schema name
SELECT source_schema, audit_schema
FROM pgaudix.status()
WHERE source_table = 'tab';

SELECT pgaudix.disable('test_a2_new.tab', drop_data := true);
DROP TABLE test_a2_new.tab;
DROP SCHEMA test_a2_new;

-- ============================================================
-- Test 35: M4 — status() reports integrity of audit objects
-- ============================================================
CREATE TABLE public.test_m4 (id int);
SELECT pgaudix.enable('public.test_m4');

-- Healthy state: all three integrity columns true
SELECT audit_table_exists, dml_trigger_exists, truncate_trigger_exists
FROM pgaudix.status()
WHERE source_table = 'test_m4';

-- Drop the audit table directly (DROP TABLE doesn't fire ddl_sync filter)
DROP TABLE public.test_m4_audit;

-- status() should now report audit_table_exists = false
SELECT audit_table_exists
FROM pgaudix.status()
WHERE source_table = 'test_m4';

-- Cleanup (disable accepts missing audit table)
SELECT pgaudix.disable('public.test_m4');
DROP TABLE public.test_m4;

-- ============================================================
-- Test 36: registry survives pg_dump/restore
-- ============================================================
-- Verified ad hoc with pg_dump / pg_restore -j 16 of 400 audited tables
-- (pg_regress drives a single session): after a restore every DDL
-- statement on a monitored table heals the registry, and concurrent heals
-- deadlocked, failing the statement that lost: tables came back without
-- their triggers or primary key (1.2.0: 4 restores of 4 failed). Healers
-- are serialized now (heal_registry()): 10 restores of 10 came back whole,
-- with every registry row healed.
-- monitored_tables (and its sequence) must be marked for dump, otherwise
-- pg_dump skips their contents because they belong to the extension
SELECT c.relname
FROM pg_catalog.pg_extension e
CROSS JOIN LATERAL unnest(e.extconfig) AS cfg(relid)
JOIN pg_catalog.pg_class c ON c.oid = cfg.relid
WHERE e.extname = 'pgaudix'
ORDER BY 1;

CREATE TABLE public.test_restore (id int, v text);
SELECT pgaudix.enable('public.test_restore');

-- Simulate a logical restore: the registry row comes back but every relation
-- got a new OID, so the stored source_oid / audit_oid point at nothing
UPDATE pgaudix.monitored_tables
SET source_oid = 4294967295, audit_oid = 4294967294
WHERE source_table = 'test_restore';

-- DDL sync must re-resolve the table by name and keep the audit table in sync
ALTER TABLE public.test_restore ADD COLUMN w int;

SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_restore_audit'
  AND column_name = 'w';

INSERT INTO public.test_restore VALUES (1, 'a', 2);

SELECT audit_operation, id, v, w
FROM public.test_restore_audit
ORDER BY audit_id;

-- The registry now holds the real OIDs again
SELECT source_oid = 'public.test_restore'::regclass       AS source_oid_healed,
       audit_oid  = 'public.test_restore_audit'::regclass AS audit_oid_healed
FROM pgaudix.monitored_tables
WHERE source_table = 'test_restore';

-- status() heals too
UPDATE pgaudix.monitored_tables
SET source_oid = 4294967295, audit_oid = NULL
WHERE source_table = 'test_restore';

SELECT audit_table_exists, dml_trigger_exists
FROM pgaudix.status()
WHERE source_table = 'test_restore';

-- disable() heals too
UPDATE pgaudix.monitored_tables
SET source_oid = 4294967295, audit_oid = NULL
WHERE source_table = 'test_restore';

SELECT pgaudix.disable('public.test_restore', drop_data := true);

SELECT count(*) AS registry_rows_left
FROM pgaudix.monitored_tables
WHERE source_table = 'test_restore';

DROP TABLE public.test_restore;

-- drop_cleanup must also match by name when the stored OID is stale
CREATE TABLE public.test_restore2 (id int);
SELECT pgaudix.enable('public.test_restore2');

UPDATE pgaudix.monitored_tables
SET source_oid = 4294967295
WHERE source_table = 'test_restore2';

DROP TABLE public.test_restore2;

SELECT count(*) AS orphan_rows
FROM pgaudix.monitored_tables
WHERE source_table = 'test_restore2';

DROP TABLE public.test_restore2_audit;

-- ============================================================
-- Test 37: ALTER COLUMN TYPE that needs USING keeps the source writable
-- ============================================================
CREATE TABLE public.test_type (id int, flag int, n int, v text);
SELECT pgaudix.enable('public.test_type');
INSERT INTO public.test_type VALUES (1, 1, 1, 'a very long string');

-- int -> boolean: history converts with an explicit cast, audit follows the type
ALTER TABLE public.test_type ALTER COLUMN flag TYPE boolean USING flag <> 0;

SELECT data_type
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_type_audit'
  AND column_name = 'flag';

INSERT INTO public.test_type VALUES (2, true, 2, 'x');

-- int -> uuid: history cannot convert; the audit column degrades to text so
-- history is kept and new (uuid) values can still be written
ALTER TABLE public.test_type ALTER COLUMN n TYPE uuid USING NULL;

SELECT data_type
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_type_audit'
  AND column_name = 'n';

INSERT INTO public.test_type VALUES (3, false, '6d1d3e3c-0b3a-4d3a-9c1e-1f4c7a2b9e10', 'y');

-- text -> varchar(3): history is too long; a text audit column is never
-- narrowed, and later DDL must not keep warning about it
ALTER TABLE public.test_type ALTER COLUMN v TYPE varchar(3) USING left(v, 3);
ALTER TABLE public.test_type ADD COLUMN extra int;

SELECT data_type
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_type_audit'
  AND column_name = 'v';

INSERT INTO public.test_type VALUES (4, true, NULL, 'z', 9);

SELECT audit_operation, id, flag, n, v, extra
FROM public.test_type_audit
ORDER BY audit_id;

SELECT pgaudix.disable('public.test_type', drop_data := true);
DROP TABLE public.test_type;

-- ============================================================
-- Test 38: source columns named like gap fillers are left alone
-- ============================================================
-- drop_me leaves a hole at attnum 2, exactly where a gap filler goes;
-- the source also has a real column with the filler's name, and one
-- that only matches the old LIKE pattern through its unescaped '_'
CREATE TABLE public.test_gapname (
    id              int,
    drop_me         int,
    _pgaudix_gap_2  int,
    xpgaudix_gap_1  text
);
ALTER TABLE public.test_gapname DROP COLUMN drop_me;

SELECT pgaudix.enable('public.test_gapname');

SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_gapname_audit'
  AND column_name NOT LIKE 'audit\_%'
ORDER BY ordinal_position;

INSERT INTO public.test_gapname VALUES (1, 2, 'x');

-- attnum alignment must still hold after the fillers are dropped
ALTER TABLE public.test_gapname ADD COLUMN later int;
INSERT INTO public.test_gapname VALUES (2, 3, 'y', 4);

SELECT audit_operation, id, _pgaudix_gap_2, xpgaudix_gap_1, later
FROM public.test_gapname_audit
ORDER BY audit_id;

SELECT pgaudix.disable('public.test_gapname', drop_data := true);
DROP TABLE public.test_gapname;

-- ============================================================
-- Test 39: pg_temp cannot shadow the types used by the API functions
-- ============================================================
-- Fresh session: PL/pgSQL resolves DECLARE types on the first call per
-- backend, so the shadowing temp tables must exist before that call
\c
CREATE TEMP TABLE text (dummy int);
CREATE TEMP TABLE name (dummy int);

CREATE TABLE public.test_shadow (id int, v pg_catalog.text);
SELECT pgaudix.enable('public.test_shadow');

INSERT INTO public.test_shadow VALUES (1, 'a');
ALTER TABLE public.test_shadow ADD COLUMN w int;
INSERT INTO public.test_shadow VALUES (2, 'b', 3);

SELECT audit_operation, id, v, w
FROM public.test_shadow_audit
ORDER BY audit_id;

SELECT dml_trigger_exists
FROM pgaudix.status()
WHERE source_table = 'test_shadow';

SELECT pgaudix.disable('public.test_shadow', drop_data := true);
DROP TABLE public.test_shadow;
DROP TABLE pg_temp.text, pg_temp.name;

-- ============================================================
-- Test 40: DROP and ADD of the same column name in one statement
-- ============================================================
CREATE TABLE public.test_dropadd (id int, c text);
SELECT pgaudix.enable('public.test_dropadd');
INSERT INTO public.test_dropadd VALUES (1, 'old');

-- PostgreSQL runs the DROP before the ADD, so the audit table must drop its
-- old "c" before adding the new one
ALTER TABLE public.test_dropadd DROP COLUMN c, ADD COLUMN c int;

SELECT column_name, data_type
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_dropadd_audit'
  AND column_name = 'c';

INSERT INTO public.test_dropadd VALUES (2, 42);

-- attnum alignment still holds afterwards
ALTER TABLE public.test_dropadd ADD COLUMN d int;
INSERT INTO public.test_dropadd VALUES (3, 43, 44);

SELECT audit_operation, id, c, d
FROM public.test_dropadd_audit
ORDER BY audit_id;

SELECT pgaudix.disable('public.test_dropadd', drop_data := true);
DROP TABLE public.test_dropadd;

-- ============================================================
-- Test 41: ADD COLUMN order must not depend on the pg_attribute scan plan
-- ============================================================
CREATE TABLE public.test_order (id int);
SELECT pgaudix.enable('public.test_order');

-- Force a heap scan of pg_attribute: the SET DEFAULT on "e" rewrites its
-- catalog row, so physical order becomes f, e
SET enable_indexscan = off;
SET enable_indexonlyscan = off;
SET enable_bitmapscan = off;
ALTER TABLE public.test_order ADD COLUMN e int, ADD COLUMN f int, ALTER COLUMN e SET DEFAULT 1;
RESET enable_indexscan;
RESET enable_indexonlyscan;
RESET enable_bitmapscan;

SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_order_audit'
  AND column_name IN ('e', 'f')
ORDER BY ordinal_position;

INSERT INTO public.test_order VALUES (1, 2, 3);

SELECT audit_operation, id, e, f
FROM public.test_order_audit
ORDER BY audit_id;

SELECT pgaudix.disable('public.test_order', drop_data := true);
DROP TABLE public.test_order;

-- ============================================================
-- Test 42: partitioned tables and table inheritance are rejected
-- ============================================================
-- Not supported: a pg_dump/pg_restore of an audited partition tree can lose
-- rows (pg_restore -j truncates a partition before loading it, and the
-- partition's triggers fire), and one of an audited inheritance child can
-- leave it unaudited (the restored child lists its inherited columns first,
-- out of line with its audit table). enable() refuses both up front and
-- creates nothing.
CREATE TABLE public.test_proot (id int, k int) PARTITION BY LIST (k);
CREATE TABLE public.test_p1 PARTITION OF public.test_proot FOR VALUES IN (1);
CREATE TABLE public.test_parent (id int);
CREATE TABLE public.test_child (extra text) INHERITS (public.test_parent);

DO $$
DECLARE
    t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['public.test_proot', 'public.test_p1',
                             'public.test_child', 'public.test_parent'] LOOP
        BEGIN
            PERFORM pgaudix.enable(t::regclass);
            RAISE NOTICE 'ERROR: enable(%) should have been refused', t;
        EXCEPTION WHEN feature_not_supported THEN
            RAISE NOTICE 'OK: %', SQLERRM;
        END;
    END LOOP;
END;
$$;

-- Nothing was registered or created
SELECT count(*) AS registry_rows
FROM pgaudix.monitored_tables
WHERE source_table IN ('test_proot', 'test_p1', 'test_child', 'test_parent');
SELECT count(*) AS audit_tables
FROM pg_catalog.pg_class
WHERE relname IN ('test_proot_audit', 'test_p1_audit', 'test_child_audit', 'test_parent_audit');
SELECT count(*) AS pgaudix_triggers
FROM pg_catalog.pg_trigger
WHERE tgname LIKE 'pgaudix\_%'
  AND tgrelid IN ('public.test_proot'::regclass, 'public.test_p1'::regclass,
                  'public.test_child'::regclass, 'public.test_parent'::regclass);

-- Once out of the hierarchy, both tables can be audited
ALTER TABLE public.test_child NO INHERIT public.test_parent;
SELECT pgaudix.enable('public.test_child');
SELECT pgaudix.enable('public.test_parent');
SELECT source_table, audit_table_exists, dml_trigger_enabled
FROM pgaudix.status()
WHERE source_table IN ('test_child', 'test_parent')
ORDER BY source_table;

SELECT pgaudix.disable('public.test_child', drop_data := true);
SELECT pgaudix.disable('public.test_parent', drop_data := true);
DROP TABLE public.test_child, public.test_parent, public.test_proot;

-- ============================================================
-- Test 43: an audited table cannot join a partition tree or an inheritance hierarchy
-- ============================================================
-- enable() refuses these tables, so DDL that would make an audited table a
-- partition (ATTACH PARTITION), an inheritance child (INHERIT) or an
-- inheritance parent (INHERIT from another table, CREATE TABLE ... INHERITS)
-- is refused by ddl_sync(), and the table stays audited as it was.
CREATE TABLE public.test_solo (id int, k int);
SELECT pgaudix.enable('public.test_solo');
CREATE TABLE public.test_other (id int, k int);
CREATE TABLE public.test_root (id int, k int) PARTITION BY LIST (k);

DO $$
DECLARE
    cmd text;
BEGIN
    FOREACH cmd IN ARRAY ARRAY[
        'ALTER TABLE public.test_root ATTACH PARTITION public.test_solo FOR VALUES IN (1)',
        'ALTER TABLE public.test_solo INHERIT public.test_other',
        'ALTER TABLE public.test_other INHERIT public.test_solo',
        'CREATE TABLE public.test_sub () INHERITS (public.test_solo)'] LOOP
        BEGIN
            EXECUTE cmd;
            RAISE NOTICE 'ERROR: should have been refused: %', cmd;
        EXCEPTION WHEN feature_not_supported THEN
            RAISE NOTICE 'OK: %', SQLERRM;
        END;
    END LOOP;
END;
$$;

-- Nothing changed: no inheritance link, no new table, still audited
SELECT count(*) AS inheritance_links
FROM pg_catalog.pg_inherits
WHERE 'public.test_solo'::regclass IN (inhrelid, inhparent);
SELECT to_regclass('public.test_sub') IS NULL AS sub_not_created;
INSERT INTO public.test_solo VALUES (1, 1);
SELECT audit_operation, id, k FROM public.test_solo_audit ORDER BY audit_id;

-- Tables that are not audited use inheritance and partitioning freely
CREATE TABLE public.test_sub () INHERITS (public.test_other);
CREATE TABLE public.test_p2 PARTITION OF public.test_root FOR VALUES IN (2);
SELECT inhrelid::regclass::text AS child, inhparent::regclass::text AS parent
FROM pg_catalog.pg_inherits
WHERE inhparent IN ('public.test_other'::regclass, 'public.test_root'::regclass)
ORDER BY 1;

-- After disable() the table is free to join
SELECT pgaudix.disable('public.test_solo', drop_data := true);
ALTER TABLE public.test_root ATTACH PARTITION public.test_solo FOR VALUES IN (1);
SELECT count(*) AS partitions FROM pg_catalog.pg_inherits
WHERE inhparent = 'public.test_root'::regclass;

DROP TABLE public.test_root, public.test_sub, public.test_other;

-- ============================================================
-- Test 44: DDL sync and drop cleanup also run under replica role
-- ============================================================
-- The DML/TRUNCATE triggers are ENABLE ALWAYS (bug #4), so the event
-- triggers must be too, otherwise DDL desyncs the audit table
SELECT evtname, evtenabled
FROM pg_catalog.pg_event_trigger
WHERE evtname LIKE 'pgaudix%'
ORDER BY evtname;

CREATE TABLE public.test_replica (id int);
CREATE TABLE public.test_replica_drop (id int);
SELECT pgaudix.enable('public.test_replica');
SELECT pgaudix.enable('public.test_replica_drop');

SET session_replication_role = replica;
ALTER TABLE public.test_replica ADD COLUMN x int;
INSERT INTO public.test_replica VALUES (1, 2);
DROP TABLE public.test_replica_drop;
RESET session_replication_role;

SELECT audit_operation, id, x
FROM public.test_replica_audit
ORDER BY audit_id;

SELECT count(*) AS orphan_rows
FROM pgaudix.monitored_tables
WHERE source_table = 'test_replica_drop';

SELECT pgaudix.disable('public.test_replica', drop_data := true);
DROP TABLE public.test_replica;
DROP TABLE public.test_replica_drop_audit;

-- ============================================================
-- Test 45: the DDL sync recursion guard cannot be forged by a regular role
-- ============================================================
CREATE ROLE pgaudix_test_guard;
CREATE TABLE public.test_guard (id int);
SELECT pgaudix.enable('public.test_guard');

-- A custom GUC can be set by anyone; it must not disable the sync
SET ROLE pgaudix_test_guard;
SET pgaudix.in_ddl_sync = 'true';
RESET ROLE;

ALTER TABLE public.test_guard ADD COLUMN x int;
INSERT INTO public.test_guard VALUES (1, 2);

SELECT audit_operation, id, x
FROM public.test_guard_audit
ORDER BY audit_id;

RESET pgaudix.in_ddl_sync;
SELECT pgaudix.disable('public.test_guard', drop_data := true);
DROP TABLE public.test_guard;
DROP ROLE pgaudix_test_guard;

-- ============================================================
-- Test 46: functions are closed to PUBLIC; enable/disable check ownership
-- ============================================================
CREATE ROLE pgaudix_test_owner;
CREATE ROLE pgaudix_test_other;
GRANT USAGE ON SCHEMA pgaudix TO pgaudix_test_owner, pgaudix_test_other;
GRANT USAGE, CREATE ON SCHEMA public TO pgaudix_test_owner, pgaudix_test_other;

CREATE TABLE public.test_priv_other (id int);
CREATE TABLE public.test_priv_other2 (id int);
ALTER TABLE public.test_priv_other OWNER TO pgaudix_test_other;
ALTER TABLE public.test_priv_other2 OWNER TO pgaudix_test_other;
SELECT pgaudix.enable('public.test_priv_other');

SET ROLE pgaudix_test_owner;
CREATE TABLE public.test_priv_own (id int, v text);

-- Schema USAGE alone grants nothing: the API and the trigger functions
-- (which run as the extension owner) must not be executable by PUBLIC
SELECT pgaudix.enable('public.test_priv_own');
SELECT count(*) FROM pgaudix.status();
CREATE TRIGGER forge AFTER INSERT ON public.test_priv_own
    FOR EACH ROW EXECUTE FUNCTION pgaudix.audit_trigger('"public"."test_priv_other_audit"');
CREATE TRIGGER forge_t AFTER TRUNCATE ON public.test_priv_own
    FOR EACH STATEMENT EXECUTE FUNCTION pgaudix.truncate_trigger('public', 'test_priv_other_audit');
RESET ROLE;

-- With EXECUTE granted, a role can only manage tables it owns
GRANT EXECUTE ON FUNCTION pgaudix.enable(regclass), pgaudix.disable(regclass, boolean),
                          pgaudix.status() TO pgaudix_test_owner;
SET ROLE pgaudix_test_owner;
SELECT pgaudix.enable('public.test_priv_own');
INSERT INTO public.test_priv_own VALUES (1, 'a');
SELECT count(*) AS visible_in_status FROM pgaudix.status();
SELECT pgaudix.enable('public.test_priv_other2');
SELECT pgaudix.disable('public.test_priv_other', drop_data := true);
RESET ROLE;

-- The other table's audit data survived, and the owner's DML was audited
SELECT count(*) AS other_audit_table_exists
FROM pg_catalog.pg_class WHERE relname = 'test_priv_other_audit';

SELECT audit_operation, id, v
FROM public.test_priv_own_audit
ORDER BY audit_id;

-- Cleanup
SELECT pgaudix.disable('public.test_priv_own', drop_data := true);
SELECT pgaudix.disable('public.test_priv_other', drop_data := true);
DROP TABLE public.test_priv_own;
DROP TABLE public.test_priv_other;
DROP TABLE public.test_priv_other2;
DROP OWNED BY pgaudix_test_owner, pgaudix_test_other;
DROP ROLE pgaudix_test_owner;
DROP ROLE pgaudix_test_other;

-- ============================================================
-- Test 48: domain columns are mirrored with the domain's base type
-- ============================================================
-- A domain carries its NOT NULL / CHECK constraints with the type name, and
-- the T row leaves every mirrored column NULL, so the audit table must use
-- the underlying base type instead
CREATE DOMAIN public.test_nn_int AS int NOT NULL;
CREATE DOMAIN public.test_pos AS numeric(8,2) CHECK (VALUE > 0);
CREATE DOMAIN public.test_nested AS public.test_pos;

CREATE DOMAIN public.test_tag AS text CHECK (VALUE <> '');

CREATE TABLE public.test_dom (
    id   int,
    a    public.test_nn_int,
    b    public.test_pos,
    c    public.test_nested,
    tags public.test_tag[],
    amts public.test_pos[]
);
SELECT pgaudix.enable('public.test_dom');

SELECT column_name, data_type, numeric_precision, numeric_scale, domain_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_dom_audit'
  AND column_name IN ('a', 'b', 'c')
ORDER BY ordinal_position;

-- Arrays of a domain are mirrored as arrays of the base type
SELECT a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod) AS audit_type
FROM pg_catalog.pg_attribute a
WHERE a.attrelid = 'public.test_dom_audit'::regclass
  AND a.attname IN ('tags', 'amts')
ORDER BY a.attnum;

INSERT INTO public.test_dom VALUES (1, 2, 3.5, 4.25, ARRAY['x', 'y'], ARRAY[1.5]);
TRUNCATE public.test_dom;

-- DDL sync must apply the same rule for added and retyped columns
ALTER TABLE public.test_dom ADD COLUMN d public.test_nn_int;
ALTER TABLE public.test_dom ALTER COLUMN id TYPE public.test_nn_int USING id;
INSERT INTO public.test_dom VALUES (2, 5, 6.5, 7.25, NULL, NULL, 8);
TRUNCATE public.test_dom;

-- and must not keep trying to "convert" the audit columns afterwards
ALTER TABLE public.test_dom ADD COLUMN e int;

SELECT column_name, data_type, domain_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_dom_audit'
  AND column_name IN ('id', 'd')
ORDER BY ordinal_position;

SELECT audit_operation, id, a, b, c, tags, amts, d
FROM public.test_dom_audit
ORDER BY audit_id;

SELECT pgaudix.disable('public.test_dom', drop_data := true);
DROP TABLE public.test_dom;
DROP DOMAIN public.test_tag;
DROP DOMAIN public.test_nested;
DROP DOMAIN public.test_pos;
DROP DOMAIN public.test_nn_int;

-- ============================================================
-- Test 49: a broken registry row must not affect DDL on other tables
-- ============================================================
CREATE TABLE public.test_broken (id int);
CREATE TABLE public.test_conflict (id int);
CREATE TABLE public.test_unrelated (id int);
SELECT pgaudix.enable('public.test_broken');
SELECT pgaudix.enable('public.test_conflict');
SELECT pgaudix.enable('public.test_unrelated');

-- Audit table dropped behind pgaudix's back
DROP TABLE public.test_broken_audit;

-- Registry drift: the source was renamed while the sync was bypassed (only a
-- superuser can do this), and the audit name it now expects is taken
CREATE TABLE public.test_conflict2_audit (x int);
INSERT INTO pgaudix.ddl_guard (pid) VALUES (pg_backend_pid());
ALTER TABLE public.test_conflict RENAME TO test_conflict2;
DELETE FROM pgaudix.ddl_guard WHERE pid = pg_backend_pid();

-- DDL on an unrelated table: no NOTICE, no error, synced normally
ALTER TABLE public.test_unrelated ADD COLUMN x int;
INSERT INTO public.test_unrelated VALUES (1, 2);

SELECT audit_operation, id, x
FROM public.test_unrelated_audit
ORDER BY audit_id;

-- The broken tables report their own problem only when they are altered
ALTER TABLE public.test_broken ADD COLUMN y int;
ALTER TABLE public.test_conflict2 ADD COLUMN y int;

-- Cleanup
SELECT pgaudix.disable('public.test_unrelated', drop_data := true);
SELECT pgaudix.disable('public.test_broken');
SELECT pgaudix.disable('public.test_conflict2');
DROP TABLE public.test_unrelated;
DROP TABLE public.test_broken;
DROP TABLE public.test_conflict2;
DROP TABLE public.test_conflict_audit;
DROP TABLE public.test_conflict2_audit;

-- ============================================================
-- Test 50: the extension's own tables cannot be audited
-- ============================================================
DO $$
BEGIN
    PERFORM pgaudix.enable('pgaudix.monitored_tables');
    RAISE NOTICE 'ERROR: enable on pgaudix.monitored_tables should have been rejected';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: enable on extension table rejected: %', SQLERRM;
END;
$$;

SELECT count(*) AS registry_audit_tables
FROM pg_catalog.pg_class
WHERE relname = 'monitored_tables_audit';

-- ============================================================
-- Test 51: DDL after the first audited row in the same session
-- ============================================================
-- The C trigger caches its INSERT plan per source relation; every kind of
-- change that alters the column list must invalidate it within the session
CREATE TABLE public.test_cache (id int, a text);
SELECT pgaudix.enable('public.test_cache');
INSERT INTO public.test_cache VALUES (1, 'a');

ALTER TABLE public.test_cache ADD COLUMN b int;
INSERT INTO public.test_cache VALUES (2, 'b', 20);

ALTER TABLE public.test_cache RENAME COLUMN b TO c;
INSERT INTO public.test_cache VALUES (3, 'c', 30);

ALTER TABLE public.test_cache ALTER COLUMN c TYPE bigint;
INSERT INTO public.test_cache VALUES (4, 'd', 40);

ALTER TABLE public.test_cache DROP COLUMN a;
INSERT INTO public.test_cache VALUES (5, 50);

ALTER TABLE public.test_cache RENAME TO test_cache2;
INSERT INTO public.test_cache2 VALUES (6, 60);

SELECT audit_operation, id, c
FROM public.test_cache2_audit
ORDER BY audit_id;

-- Disable and re-enable in the same session
SELECT pgaudix.disable('public.test_cache2', drop_data := true);
INSERT INTO public.test_cache2 VALUES (7, 70);
SELECT pgaudix.enable('public.test_cache2');
INSERT INTO public.test_cache2 VALUES (8, 80);

SELECT audit_operation, id, c
FROM public.test_cache2_audit
ORDER BY audit_id;

SELECT pgaudix.disable('public.test_cache2', drop_data := true);
DROP TABLE public.test_cache2;

-- ============================================================
-- Test 52: audit_app_user / audit_app_user_ip record what the application sets via GUC
-- ============================================================
-- A SaaS connects with one PostgreSQL role, so audit_user cannot identify
-- the end user and audit_client_addr is the application server. The
-- application sets pgaudix.app_user and pgaudix.app_user_ip per transaction
-- and the audit row records them; NULL when nothing was set.
CREATE TABLE public.test_appuser (id int, v text);
SELECT pgaudix.enable('public.test_appuser');

INSERT INTO public.test_appuser VALUES (1, 'anonymous');

BEGIN;
    SET LOCAL pgaudix.app_user = 'user-4711';
    SET LOCAL pgaudix.app_user_ip = '203.0.113.7';
    INSERT INTO public.test_appuser VALUES (2, 'by 4711');
    UPDATE public.test_appuser SET v = 'by 4711 again' WHERE id = 2;
COMMIT;

-- SET LOCAL ends with the transaction
INSERT INTO public.test_appuser VALUES (3, 'anonymous again');

-- The IP is free text: whatever the application saw (proxy lists included)
BEGIN;
    SET LOCAL pgaudix.app_user_ip = '2001:db8::1, 10.0.0.2';
    DELETE FROM public.test_appuser WHERE id = 1;
COMMIT;

SELECT audit_operation, id, v, audit_app_user, audit_app_user_ip,
       audit_user = session_user AS pg_user_ok
FROM public.test_appuser_audit
ORDER BY audit_id;

-- psql prints NULL and '' the same way: once a session has run SET LOCAL on
-- a custom GUC, current_setting(..., true) returns '' instead of NULL for
-- the rest of the session, so an unattributed row must still be NULL (not
-- an empty string) or `WHERE audit_app_user IS NULL` misses it (pooled
-- connections reuse backends across requests).
SELECT id, audit_app_user IS NULL AS user_is_null,
       audit_app_user_ip IS NULL AS ip_is_null
FROM public.test_appuser_audit
ORDER BY audit_id;

-- Metadata columns come first, then mirrored columns; DDL sync still aligns
SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_appuser_audit'
ORDER BY ordinal_position;

ALTER TABLE public.test_appuser ADD COLUMN w int;
INSERT INTO public.test_appuser VALUES (4, 'x', 40);

SELECT audit_operation, id, v, w
FROM public.test_appuser_audit
WHERE id = 4;

SELECT pgaudix.disable('public.test_appuser', drop_data := true);
DROP TABLE public.test_appuser;

-- The new metadata names are reserved
CREATE TABLE public.test_appuser_clash (id int, audit_app_user text);
DO $$
BEGIN
    PERFORM pgaudix.enable('public.test_appuser_clash');
    RAISE NOTICE 'ERROR: enable should have rejected a source column named audit_app_user';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: reserved name rejected';
END;
$$;
DROP TABLE public.test_appuser_clash;
CREATE TABLE public.test_appuser_clash (id int, audit_app_user_ip text);
DO $$
BEGIN
    PERFORM pgaudix.enable('public.test_appuser_clash');
    RAISE NOTICE 'ERROR: enable should have rejected a source column named audit_app_user_ip';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: reserved name rejected';
END;
$$;
DROP TABLE public.test_appuser_clash;

-- ============================================================
-- Test 53: dropping the source drops its audit table
-- ============================================================
CREATE TABLE public.test_dropsrc (id int);
SELECT pgaudix.enable('public.test_dropsrc');
INSERT INTO public.test_dropsrc VALUES (1);
DROP TABLE public.test_dropsrc;

SELECT count(*) AS audit_tables_left
FROM pg_catalog.pg_class
WHERE relname = 'test_dropsrc_audit';

-- A table recreated with the same name can be audited again
CREATE TABLE public.test_dropsrc (id int, v text);
SELECT pgaudix.enable('public.test_dropsrc');
INSERT INTO public.test_dropsrc VALUES (2, 'again');

SELECT audit_operation, id, v
FROM public.test_dropsrc_audit
ORDER BY audit_id;

SELECT pgaudix.disable('public.test_dropsrc', drop_data := true);
DROP TABLE public.test_dropsrc;

-- Source and audit dropped by the same statement
CREATE SCHEMA test_dropschema;
CREATE TABLE test_dropschema.t (id int);
SELECT pgaudix.enable('test_dropschema.t');
DROP SCHEMA test_dropschema CASCADE;

SELECT count(*) AS registry_rows_left
FROM pgaudix.monitored_tables
WHERE source_schema = 'test_dropschema';

-- ============================================================
-- Test 54: no dead "enabled" flag in the registry
-- ============================================================
-- Auditing is either on (registered) or off (disable()); a flag nobody sets
-- would only mislead an operator into editing the registry by hand
SELECT count(*) AS enabled_columns
FROM information_schema.columns
WHERE (table_schema = 'pgaudix' AND table_name = 'monitored_tables' AND column_name = 'enabled')
   OR (table_schema = 'pgaudix' AND table_name = 'status' AND column_name = 'enabled');

SELECT count(*) AS enabled_in_status
FROM pg_catalog.pg_proc p
CROSS JOIN LATERAL unnest(p.proargnames) AS a(name)
WHERE p.proname = 'status' AND p.pronamespace = 'pgaudix'::regnamespace
  AND a.name = 'enabled';

-- ============================================================
-- Test 55: scenarios inherited from the retired bug-confirmation script
-- ============================================================
-- Two ALTERs in one transaction are both synced (recursion guard released)
CREATE TABLE public.test_twoalter (id int);
SELECT pgaudix.enable('public.test_twoalter');
BEGIN;
    ALTER TABLE public.test_twoalter ADD COLUMN a int;
    ALTER TABLE public.test_twoalter ADD COLUMN b int;
COMMIT;
INSERT INTO public.test_twoalter VALUES (1, 2, 3);
SELECT audit_operation, id, a, b FROM public.test_twoalter_audit;
SELECT pgaudix.disable('public.test_twoalter', drop_data := true);
DROP TABLE public.test_twoalter;

-- ALTER TABLE ... SET SCHEMA moves the audit table along
CREATE SCHEMA test_ss_old;
CREATE SCHEMA test_ss_new;
CREATE TABLE test_ss_old.t (id int, v text);
SELECT pgaudix.enable('test_ss_old.t');
ALTER TABLE test_ss_old.t SET SCHEMA test_ss_new;
INSERT INTO test_ss_new.t VALUES (1, 'moved');
SELECT audit_operation, id, v FROM test_ss_new.t_audit;
SELECT source_schema, audit_schema FROM pgaudix.status() WHERE source_table = 't';
SELECT pgaudix.disable('test_ss_new.t', drop_data := true);
DROP TABLE test_ss_new.t;
DROP SCHEMA test_ss_old;
DROP SCHEMA test_ss_new;

-- The audit-name length guard counts bytes: 30 multibyte chars = 60 bytes,
-- plus "_audit" exceeds NAMEDATALEN even though it is only 36 characters
DO $$
DECLARE
    src text := repeat(chr(225), 30);
BEGIN
    EXECUTE format('CREATE TABLE public.%I (id int)', src);
    BEGIN
        PERFORM pgaudix.enable(format('public.%I', src)::regclass);
        RAISE NOTICE 'ERROR: enable should have rejected a 60-byte name';
    EXCEPTION WHEN OTHERS THEN
        RAISE NOTICE 'OK: multibyte name rejected';
    END;
    EXECUTE format('DROP TABLE public.%I', src);
END;
$$;

-- A source whose attnum span would overflow 1600 audit columns is rejected
-- with a pgaudix error, not the generic "tables can have at most 1600 columns"
DO $$
DECLARE
    cols  text;
    drops text;
BEGIN
    SELECT string_agg(format('c%s int', g), ', ') INTO cols FROM generate_series(1, 1595) g;
    EXECUTE format('CREATE TABLE public.test_wide (id int, %s)', cols);
    SELECT string_agg(format('DROP COLUMN c%s', g), ', ') INTO drops FROM generate_series(1, 1594) g;
    EXECUTE format('ALTER TABLE public.test_wide %s', drops);
    BEGIN
        PERFORM pgaudix.enable('public.test_wide');
        RAISE NOTICE 'ERROR: enable should have rejected the attnum span';
    EXCEPTION WHEN OTHERS THEN
        RAISE NOTICE 'OK: % ', SQLERRM;
    END;
    DROP TABLE public.test_wide;
END;
$$;

-- An UNLOGGED source gets an UNLOGGED audit table
CREATE UNLOGGED TABLE public.test_unlogged (id int);
SELECT pgaudix.enable('public.test_unlogged');
SELECT relname, relpersistence
FROM pg_catalog.pg_class
WHERE relname IN ('test_unlogged', 'test_unlogged_audit')
ORDER BY relname;
SELECT pgaudix.disable('public.test_unlogged', drop_data := true);
DROP TABLE public.test_unlogged;

-- ============================================================
-- Test 56: reserved metadata names in ADD / RENAME COLUMN give a clear error
-- ============================================================
CREATE TABLE public.test_reserved (id int, x int);
SELECT pgaudix.enable('public.test_reserved');

DO $$
BEGIN
    ALTER TABLE public.test_reserved RENAME COLUMN x TO audit_user;
    RAISE NOTICE 'ERROR: rename to a reserved name should have been rejected';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END;
$$;

DO $$
BEGIN
    ALTER TABLE public.test_reserved ADD COLUMN audit_id int;
    RAISE NOTICE 'ERROR: adding a reserved name should have been rejected';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END;
$$;

-- The table is untouched and still audited
INSERT INTO public.test_reserved VALUES (1, 2);
SELECT audit_operation, id, x FROM public.test_reserved_audit;

SELECT pgaudix.disable('public.test_reserved', drop_data := true);
DROP TABLE public.test_reserved;

-- ============================================================
-- Test 57: heal_registry() must not trust an OID that now belongs to another table
-- ============================================================
-- After pg_dump/restore the registry keeps the old OIDs. If one of them was
-- reused by an unrelated relation in the new cluster, the row still has to be
-- re-resolved by name; existence of the OID alone proves nothing.
CREATE TABLE public.test_heal_src (id int);
CREATE TABLE public.test_heal_other (id int);
CREATE TABLE public.test_heal_other_audit (id int);
SELECT pgaudix.enable('public.test_heal_src');

-- Simulate the collision: both stored OIDs exist but belong to other relations
UPDATE pgaudix.monitored_tables
SET source_oid = 'public.test_heal_other'::regclass,
    audit_oid  = 'public.test_heal_other_audit'::regclass
WHERE source_table = 'test_heal_src';

SELECT pgaudix.heal_registry();
SELECT source_oid = 'public.test_heal_src'::regclass       AS source_healed,
       audit_oid  = 'public.test_heal_src_audit'::regclass AS audit_healed
FROM pgaudix.monitored_tables
WHERE source_table = 'test_heal_src';

-- DDL on the unrelated table must not touch it or the audit table
ALTER TABLE public.test_heal_other ADD COLUMN x int;
SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_heal_other_audit'
ORDER BY ordinal_position;
SELECT tgname FROM pg_catalog.pg_trigger
WHERE tgrelid = 'public.test_heal_other'::regclass AND NOT tgisinternal;

-- Dropping the unrelated table (colliding OID, no heal has run yet) must not
-- drop the real audit table nor deregister the real source
UPDATE pgaudix.monitored_tables
SET source_oid = 'public.test_heal_other'::regclass
WHERE source_table = 'test_heal_src';
DROP TABLE public.test_heal_other;
SELECT to_regclass('public.test_heal_src_audit') IS NOT NULL AS audit_exists,
       (SELECT count(*) FROM pgaudix.monitored_tables WHERE source_table = 'test_heal_src') AS registry_rows;
INSERT INTO public.test_heal_src VALUES (1);
SELECT audit_operation, id FROM public.test_heal_src_audit;

-- Same collision, but the real source lost its trigger (restore where the
-- .so was missing): the row cannot be healed, and dropping the colliding
-- table must still leave the audit table alone
CREATE TABLE public.test_heal_other (id int);
DROP TRIGGER pgaudix_audit_trigger ON public.test_heal_src;
UPDATE pgaudix.monitored_tables
SET source_oid = 'public.test_heal_other'::regclass
WHERE source_table = 'test_heal_src';
DROP TABLE public.test_heal_other;
SELECT to_regclass('public.test_heal_src_audit') IS NOT NULL AS audit_exists,
       (SELECT count(*) FROM pgaudix.monitored_tables WHERE source_table = 'test_heal_src') AS registry_rows;

-- Dropping the real source now that nothing ties it to the registration
-- (no trigger, no OID) keeps the registration and its audit table: it looks
-- exactly like an unrelated table carrying a stale registration's name
-- (test 68), and the audit table may hold history. disable() removes them.
DROP TABLE public.test_heal_src;
SELECT to_regclass('public.test_heal_src_audit') IS NOT NULL AS audit_exists,
       (SELECT count(*) FROM pgaudix.monitored_tables WHERE source_table = 'test_heal_src') AS registry_rows;
CREATE TABLE public.test_heal_src (id int);
SELECT pgaudix.disable('public.test_heal_src', drop_data := true);
SELECT to_regclass('public.test_heal_src_audit') IS NOT NULL AS audit_exists,
       (SELECT count(*) FROM pgaudix.monitored_tables WHERE source_table = 'test_heal_src') AS registry_rows;
DROP TABLE public.test_heal_src;
DROP TABLE IF EXISTS public.test_heal_other_audit;

-- ============================================================
-- Test 58: drop_cleanup() must only fall back to the name when the OID is stale
-- ============================================================
-- A registry row whose source_oid is still valid identifies its table by OID.
-- Dropping an unrelated table that merely carries the recorded name must not
-- drop the audit table nor delete the row.
CREATE TABLE public.test_dc_src (id int);
SELECT pgaudix.enable('public.test_dc_src');

-- Simulate stale names with a valid OID
UPDATE pgaudix.monitored_tables
SET source_table = 'test_dc_unrelated'
WHERE source_oid = 'public.test_dc_src'::regclass;

CREATE TABLE public.test_dc_unrelated (id int);
DROP TABLE public.test_dc_unrelated;

SELECT to_regclass('public.test_dc_src_audit') IS NOT NULL AS audit_exists,
       (SELECT count(*) FROM pgaudix.monitored_tables
        WHERE source_oid = 'public.test_dc_src'::regclass) AS registry_rows;
INSERT INTO public.test_dc_src VALUES (1);
SELECT audit_operation, id FROM public.test_dc_src_audit;

SELECT pgaudix.disable('public.test_dc_src', drop_data := true);
DROP TABLE public.test_dc_src;

-- ============================================================
-- Test 59: every TRUNCATE is recorded, also inside one top-level statement
-- ============================================================
-- A second TRUNCATE of the same table issued from a DO block or PL/pgSQL
-- function (same statement_timestamp()) is a separate operation.
CREATE TABLE public.test_trunc2 (id int);
SELECT pgaudix.enable('public.test_trunc2');

DO $$
BEGIN
    TRUNCATE public.test_trunc2;
    INSERT INTO public.test_trunc2 VALUES (1);
    TRUNCATE public.test_trunc2;
END;
$$;

SELECT audit_operation, count(*)
FROM public.test_trunc2_audit
GROUP BY audit_operation
ORDER BY audit_operation;

SELECT pgaudix.disable('public.test_trunc2', drop_data := true);
DROP TABLE public.test_trunc2;

-- ============================================================
-- Test 60: status() works in a read-only transaction
-- ============================================================
-- status() is the inspection tool; it must work on a hot standby or under
-- SET TRANSACTION READ ONLY even when the registry still has stale OIDs.
CREATE TABLE public.test_ro (id int);
SELECT pgaudix.enable('public.test_ro');

-- Simulate a stale audit OID left by a restore
UPDATE pgaudix.monitored_tables
SET audit_oid = 0
WHERE source_oid = 'public.test_ro'::regclass;

BEGIN;
SET TRANSACTION READ ONLY;
SELECT source_table, audit_table, audit_table_exists, dml_trigger_exists
FROM pgaudix.status()
WHERE source_table = 'test_ro';
COMMIT;

SELECT pgaudix.disable('public.test_ro', drop_data := true);
DROP TABLE public.test_ro;

-- ============================================================
-- Test 62: heal_registry() survives OIDs swapped between monitored tables
-- ============================================================
-- After a restore two monitored tables can hold each other's old OID (OID
-- reuse). Healing row by row under the UNIQUE on source_oid raised a
-- duplicate-key error and left the extension unusable in the database
-- (every enable()/disable()/DDL calls heal_registry()).
CREATE TABLE public.test_swap_a (id int);
CREATE TABLE public.test_swap_b (id int);
SELECT pgaudix.enable('public.test_swap_a');
SELECT pgaudix.enable('public.test_swap_b');

-- (a restored registry holds the old OIDs, which never collide with each
-- other; the simulation releases them first because of the UNIQUE)
UPDATE pgaudix.monitored_tables
SET source_oid = NULL
WHERE source_table IN ('test_swap_a', 'test_swap_b');
UPDATE pgaudix.monitored_tables
SET source_oid = CASE source_table
                     WHEN 'test_swap_a' THEN 'public.test_swap_b'::regclass
                     ELSE 'public.test_swap_a'::regclass
                 END
WHERE source_table IN ('test_swap_a', 'test_swap_b');

ALTER TABLE public.test_swap_a ADD COLUMN x int;

SELECT source_table,
       source_oid = ('public.' || source_table)::regclass AS source_healed
FROM pgaudix.monitored_tables
WHERE source_table IN ('test_swap_a', 'test_swap_b')
ORDER BY source_table;
SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_swap_a_audit'
  AND column_name NOT LIKE 'audit\_%'
ORDER BY ordinal_position;

-- The extension is still usable afterwards
CREATE TABLE public.test_swap_c (id int);
SELECT pgaudix.enable('public.test_swap_c');
INSERT INTO public.test_swap_a VALUES (1, 10);
INSERT INTO public.test_swap_b VALUES (2);
SELECT 'a' AS t, audit_operation, id FROM public.test_swap_a_audit
UNION ALL
SELECT 'b', audit_operation, id FROM public.test_swap_b_audit
ORDER BY 1;

-- One-directional reuse: the registered OID of a source that was not
-- restored now belongs to another monitored table. That row is an orphan
-- (no table carries its name) and must not borrow the other table's OID:
-- DDL on the live table used to fail trying to rename the orphan's audit
-- table over the live audit table.
ALTER EVENT TRIGGER pgaudix_drop_cleanup DISABLE;
DROP TABLE public.test_swap_c;
ALTER EVENT TRIGGER pgaudix_drop_cleanup ENABLE ALWAYS;
-- (b's own row holds its pre-restore OID, which no longer exists)
UPDATE pgaudix.monitored_tables
SET source_oid = 4294967295
WHERE source_table = 'test_swap_b';
UPDATE pgaudix.monitored_tables
SET source_oid = 'public.test_swap_b'::regclass
WHERE source_table = 'test_swap_c';

ALTER TABLE public.test_swap_b ADD COLUMN y int;

SELECT source_table, audit_table_exists, dml_trigger_exists
FROM pgaudix.status()
WHERE source_table LIKE 'test\_swap\_%'
ORDER BY source_table;
SELECT source_table, source_oid IS NULL AS source_unknown
FROM pgaudix.monitored_tables
WHERE source_table = 'test_swap_c';
INSERT INTO public.test_swap_b VALUES (3, 30);
SELECT audit_operation, id, y FROM public.test_swap_b_audit ORDER BY audit_id;

-- A new table with the orphan's name is not registered over it (its audit
-- table may still hold history); disable() removes the orphan first
CREATE TABLE public.test_swap_c (id int);
DO $$
BEGIN
    PERFORM pgaudix.enable('public.test_swap_c');
    RAISE NOTICE 'ERROR: enable should have reported the orphan registration';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END;
$$;
SELECT pgaudix.disable('public.test_swap_c', drop_data := true);
SELECT to_regclass('public.test_swap_c_audit') IS NULL AS orphan_audit_dropped,
       (SELECT count(*) FROM pgaudix.monitored_tables WHERE source_table = 'test_swap_c') AS registry_rows;
SELECT pgaudix.enable('public.test_swap_c');
INSERT INTO public.test_swap_c VALUES (1);
SELECT audit_operation, id FROM public.test_swap_c_audit;

SELECT pgaudix.disable('public.test_swap_a', drop_data := true);
SELECT pgaudix.disable('public.test_swap_b', drop_data := true);
SELECT pgaudix.disable('public.test_swap_c', drop_data := true);
DROP TABLE public.test_swap_a, public.test_swap_b, public.test_swap_c;

-- ============================================================
-- Test 63: heal_registry() must not bind a source to another table's audit log
-- ============================================================
-- When the registered audit name no longer resolves, a stored audit OID that
-- still exists was kept as long as the relation looked like an audit table.
-- Every audit table looks like one, so an OID reused by another monitored
-- table's audit table captured that table's log: the next DDL renamed it.
CREATE TABLE public.test_bind_c (id int);
CREATE TABLE public.test_bind_d (id int);
SELECT pgaudix.enable('public.test_bind_c');
SELECT pgaudix.enable('public.test_bind_d');
INSERT INTO public.test_bind_d VALUES (1);

DROP TABLE public.test_bind_c_audit;
UPDATE pgaudix.monitored_tables
SET audit_oid = 'public.test_bind_d_audit'::regclass
WHERE source_table = 'test_bind_c';

DO $$
BEGIN
    ALTER TABLE public.test_bind_c ADD COLUMN z int;
    RAISE NOTICE 'ERROR: DDL on a source without audit table should fail';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END;
$$;

SELECT to_regclass('public.test_bind_d_audit') IS NOT NULL AS d_audit_intact,
       to_regclass('public.test_bind_c_audit') IS NULL     AS c_audit_still_gone;
INSERT INTO public.test_bind_d VALUES (2);
SELECT audit_operation, id FROM public.test_bind_d_audit ORDER BY audit_id;
SELECT source_table, audit_table_exists
FROM pgaudix.status()
WHERE source_table LIKE 'test\_bind\_%'
ORDER BY source_table;

SELECT pgaudix.disable('public.test_bind_c');
SELECT pgaudix.disable('public.test_bind_d', drop_data := true);
DROP TABLE public.test_bind_c, public.test_bind_d;

-- ============================================================
-- Test 64: RENAME TABLE to a name whose audit name would overflow NAMEDATALEN
-- ============================================================
-- enable() rejects such names, but the DDL-sync pre-pass built the new audit
-- name in a `name` variable and let PostgreSQL truncate it silently.
CREATE TABLE public.test_ren_short (id int);
SELECT pgaudix.enable('public.test_ren_short');
INSERT INTO public.test_ren_short VALUES (1);

DO $$
BEGIN
    ALTER TABLE public.test_ren_short
        RENAME TO renamed_to_a_name_so_long_that_its_audit_name_overflows_63;
    RAISE NOTICE 'ERROR: rename to an overlong name should have been rejected';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: rename rejected: %', SQLERRM;
END;
$$;

-- Nothing changed: source keeps its name, audit table and trigger intact
SELECT source_table, audit_table, audit_table_exists, dml_trigger_exists
FROM pgaudix.status()
WHERE source_table LIKE 'test\_ren\_%' OR source_table LIKE 'renamed\_%';
INSERT INTO public.test_ren_short VALUES (2);
SELECT audit_operation, id FROM public.test_ren_short_audit ORDER BY audit_id;

-- A rename that still fits works as before (57 bytes + '_audit' = 63)
ALTER TABLE public.test_ren_short
    RENAME TO renamed_to_a_name_that_fits_exactly_in_sixty_three_bytes_;
SELECT source_table, audit_table
FROM pgaudix.status()
WHERE source_table LIKE 'renamed\_%';

SELECT pgaudix.disable('public.renamed_to_a_name_that_fits_exactly_in_sixty_three_bytes_',
                       drop_data := true);
DROP TABLE public.renamed_to_a_name_that_fits_exactly_in_sixty_three_bytes_;

-- ============================================================
-- Test 66: a nested audit trigger survives a plan invalidated mid-execution
-- ============================================================
-- A user trigger on the audit table writes back to the source while the
-- source's cached audit plan is executing. If a relcache invalidation for
-- the source arrives in between (ANALYZE here; VACUUM or a concurrent DDL
-- in general), the nested trigger call found the entry stale and in use and
-- aborted the outer DML instead of preparing a private plan.
CREATE TABLE public.test_nested (id int, v text);
SELECT pgaudix.enable('public.test_nested');

CREATE FUNCTION public.test_nested_fn() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.v = 'outer' THEN
        ANALYZE public.test_nested;
        INSERT INTO public.test_nested VALUES (NEW.id + 100, 'inner');
    END IF;
    RETURN NULL;
END;
$$;
CREATE TRIGGER test_nested_tg AFTER INSERT ON public.test_nested_audit
    FOR EACH ROW EXECUTE FUNCTION public.test_nested_fn();

INSERT INTO public.test_nested VALUES (1, 'outer');
SELECT audit_operation, id, v FROM public.test_nested_audit ORDER BY audit_id;

-- The rebuilt cached plan keeps working afterwards, also after DDL
INSERT INTO public.test_nested VALUES (2, 'plain');
ALTER TABLE public.test_nested ADD COLUMN w int;
INSERT INTO public.test_nested VALUES (3, 'outer', 30);
SELECT audit_operation, id, v, w FROM public.test_nested_audit ORDER BY audit_id;

SELECT pgaudix.disable('public.test_nested', drop_data := true);
DROP TABLE public.test_nested;
DROP FUNCTION public.test_nested_fn();

-- ============================================================
-- Test 67: a dropped slot in the audit table must not swallow a new column
-- ============================================================
-- ADD-column detection treated a DROPPED audit attribute at the source
-- column's slot as "already mirrored": the new source column was never added
-- and every DML on the source failed (column missing in the audit table).
-- A dropped slot cannot be reused (attnums are never recycled), so the DDL
-- is refused with a message that says how to rebuild the audit table, and
-- the source keeps being audited as it was.
CREATE TABLE public.test_slot (id int, a int);
SELECT pgaudix.enable('public.test_slot');
INSERT INTO public.test_slot VALUES (1, 10);

-- A column added and dropped directly on the audit table (only a WARNING)
-- leaves a dropped attribute exactly where the next source column would land
ALTER TABLE public.test_slot_audit ADD COLUMN junk int;
ALTER TABLE public.test_slot_audit DROP COLUMN junk;

DO $$
BEGIN
    ALTER TABLE public.test_slot ADD COLUMN b int;
    RAISE NOTICE 'ERROR: the ALTER should have been refused (audit table out of alignment)';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END;
$$;

-- The source is unchanged and still audited
SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_slot'
ORDER BY ordinal_position;
INSERT INTO public.test_slot VALUES (2, 20);
UPDATE public.test_slot SET a = 21 WHERE id = 2;
SELECT audit_operation, id, a FROM public.test_slot_audit ORDER BY audit_id;

-- Rebuilding as the message says (keeping the old log aside) works
SELECT pgaudix.disable('public.test_slot');
ALTER TABLE public.test_slot_audit RENAME TO test_slot_audit_old;
SELECT pgaudix.enable('public.test_slot');
ALTER TABLE public.test_slot ADD COLUMN b int;
INSERT INTO public.test_slot VALUES (3, 30, 300);
SELECT audit_operation, id, a, b FROM public.test_slot_audit ORDER BY audit_id;
SELECT count(*) AS old_log_rows FROM public.test_slot_audit_old;

SELECT pgaudix.disable('public.test_slot', drop_data := true);
DROP TABLE public.test_slot, public.test_slot_audit_old;

-- ============================================================
-- Test 68: dropping an unrelated table must not remove an orphan's audit table
-- ============================================================
-- drop_cleanup() matched an orphan registration (source lost on a restore,
-- source_oid NULL) by name alone: creating and dropping an unrelated table
-- with that name dropped the orphan's audit table and its history, which
-- enable() refuses to replace precisely because it may hold history. Only a
-- table that carried the pgaudix DML trigger was a source.
CREATE TABLE public.test_orph (id int);
SELECT pgaudix.enable('public.test_orph');
INSERT INTO public.test_orph VALUES (1), (2);

-- Restore that left the source out: the registry row and the audit table
-- survive, the source does not
ALTER EVENT TRIGGER pgaudix_drop_cleanup DISABLE;
DROP TABLE public.test_orph;
ALTER EVENT TRIGGER pgaudix_drop_cleanup ENABLE ALWAYS;

-- An unrelated table takes the name and goes away again
CREATE TABLE public.test_orph (a text);
DROP TABLE public.test_orph;

SELECT to_regclass('public.test_orph_audit') IS NOT NULL AS orphan_audit_kept,
       (SELECT count(*) FROM pgaudix.monitored_tables
        WHERE source_table = 'test_orph') AS registry_rows;
SELECT audit_operation, id FROM public.test_orph_audit ORDER BY audit_id;
SELECT source_table, audit_table_exists, dml_trigger_exists
FROM pgaudix.status()
WHERE source_table = 'test_orph';

-- disable() is still the way to remove the orphan
CREATE TABLE public.test_orph (a text);
SELECT pgaudix.disable('public.test_orph', drop_data := true);
SELECT to_regclass('public.test_orph_audit') IS NULL AS orphan_audit_dropped,
       (SELECT count(*) FROM pgaudix.monitored_tables
        WHERE source_table = 'test_orph') AS registry_rows;

-- A real source drop still cleans up after itself
SELECT pgaudix.enable('public.test_orph');
DROP TABLE public.test_orph;
SELECT to_regclass('public.test_orph_audit') IS NULL AS audit_dropped,
       (SELECT count(*) FROM pgaudix.monitored_tables
        WHERE source_table = 'test_orph') AS registry_rows;

-- ============================================================
-- Test 69: RENAME onto an orphan's name must not hand the table to the orphan
-- ============================================================
-- heal_registry() re-bound a registration by name to any relation carrying
-- pgaudix_audit_trigger. Renaming a monitored table onto the name of an
-- orphan registration gave the orphan the live table's OID and turned the
-- live registration into the orphan: the trigger kept writing to the old
-- audit table while status() reported the orphan's. A relation is the source
-- of a registration only if its trigger names that registration's audit
-- table; the rename is refused while the stale registration exists.
CREATE TABLE public.test_ren_y (id int);
SELECT pgaudix.enable('public.test_ren_y');
INSERT INTO public.test_ren_y VALUES (1);
ALTER EVENT TRIGGER pgaudix_drop_cleanup DISABLE;
DROP TABLE public.test_ren_y;
ALTER EVENT TRIGGER pgaudix_drop_cleanup ENABLE ALWAYS;

CREATE TABLE public.test_ren_x (id int);
SELECT pgaudix.enable('public.test_ren_x');
INSERT INTO public.test_ren_x VALUES (10);

DO $$
BEGIN
    ALTER TABLE public.test_ren_x RENAME TO test_ren_y;
    RAISE NOTICE 'ERROR: the RENAME should have been refused (stale registration)';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END;
$$;

-- Same when the orphan's audit table is already gone: the registry row alone
-- blocks the name
DROP TABLE public.test_ren_y_audit;
DO $$
BEGIN
    ALTER TABLE public.test_ren_x RENAME TO test_ren_y;
    RAISE NOTICE 'ERROR: the RENAME should have been refused (stale registration)';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END;
$$;

-- Nothing moved: x is still bound to its own table, y is still the orphan
SELECT source_table,
       source_oid = 'public.test_ren_x'::regclass AS bound_to_x,
       source_oid IS NULL AS orphan
FROM pgaudix.monitored_tables
WHERE source_table LIKE 'test\_ren\_%'
ORDER BY source_table;
INSERT INTO public.test_ren_x VALUES (11);
SELECT audit_operation, id FROM public.test_ren_x_audit ORDER BY audit_id;

-- Once the orphan is removed the rename goes through and is tracked
CREATE TABLE public.test_ren_y (id int);
SELECT pgaudix.disable('public.test_ren_y');
DROP TABLE public.test_ren_y;
ALTER TABLE public.test_ren_x RENAME TO test_ren_y;
INSERT INTO public.test_ren_y VALUES (12);
SELECT audit_operation, id FROM public.test_ren_y_audit ORDER BY audit_id;
SELECT source_table, audit_table, audit_table_exists, dml_trigger_exists
FROM pgaudix.status()
WHERE source_table LIKE 'test\_ren\_%'
ORDER BY source_table;

SELECT pgaudix.disable('public.test_ren_y', drop_data := true);
DROP TABLE public.test_ren_y;

-- ============================================================
-- Test 72: enable() with audit_schema creates the audit table there
-- ============================================================
CREATE SCHEMA test_aud;
CREATE TABLE public.test_pin (id int PRIMARY KEY, name text);

SELECT pgaudix.enable('public.test_pin', audit_schema := 'test_aud');

-- The audit table lives in test_aud only
SELECT n.nspname, c.relname
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relname = 'test_pin_audit'
ORDER BY n.nspname;
SELECT source_schema, source_table, audit_schema, audit_table,
       audit_table_exists, dml_trigger_enabled, truncate_trigger_enabled
FROM pgaudix.status()
WHERE source_table = 'test_pin';

BEGIN;
SET LOCAL pgaudix.app_user = 'user-72';
SET LOCAL pgaudix.app_user_ip = '203.0.113.72';
INSERT INTO public.test_pin VALUES (1, 'a');
UPDATE public.test_pin SET name = 'b' WHERE id = 1;
DELETE FROM public.test_pin WHERE id = 1;
COMMIT;
INSERT INTO public.test_pin VALUES (2, 'c');
TRUNCATE public.test_pin;
SELECT audit_operation, audit_app_user, audit_app_user_ip, id, name
FROM test_aud.test_pin_audit ORDER BY audit_id;

-- audit_schema := NULL keeps the 1.0.0 behaviour (same schema as the source)
CREATE TABLE public.test_pin_null (id int);
SELECT pgaudix.enable('public.test_pin_null', audit_schema := NULL);
SELECT audit_schema, audit_table FROM pgaudix.status() WHERE source_table = 'test_pin_null';
SELECT pgaudix.disable('public.test_pin_null', drop_data := true);
DROP TABLE public.test_pin_null;

-- ============================================================
-- Test 73: DDL sync on a source audited into another schema
-- ============================================================
ALTER TABLE public.test_pin ADD COLUMN qty int;
ALTER TABLE public.test_pin RENAME COLUMN name TO title;
ALTER TABLE public.test_pin ALTER COLUMN qty TYPE bigint;
ALTER TABLE public.test_pin DROP COLUMN title;
INSERT INTO public.test_pin VALUES (3, 30);
SELECT column_name, data_type
FROM information_schema.columns
WHERE table_schema = 'test_aud' AND table_name = 'test_pin_audit'
  AND column_name NOT LIKE 'audit\_%'
ORDER BY ordinal_position;
SELECT audit_operation, id, qty FROM test_aud.test_pin_audit
WHERE audit_operation = 'I' AND id = 3;

-- ============================================================
-- Test 74: RENAME of the source renames the audit table inside its schema
-- ============================================================
ALTER TABLE public.test_pin RENAME TO test_pin2;
SELECT n.nspname, c.relname
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relname LIKE 'test\_pin%\_audit'
ORDER BY n.nspname, c.relname;
INSERT INTO public.test_pin2 VALUES (4, 40);
SELECT audit_operation, id FROM test_aud.test_pin2_audit WHERE id = 4;
SELECT source_schema, source_table, audit_schema, audit_table, dml_trigger_enabled
FROM pgaudix.status() WHERE source_table = 'test_pin2';

-- ============================================================
-- Test 75: SET SCHEMA of the source leaves the audit table where it is
-- ============================================================
CREATE SCHEMA test_src;
ALTER TABLE public.test_pin2 SET SCHEMA test_src;
SELECT n.nspname, c.relname
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relname = 'test_pin2_audit';
INSERT INTO test_src.test_pin2 VALUES (5, 50);
SELECT audit_operation, id FROM test_aud.test_pin2_audit WHERE id = 5;
SELECT source_schema, source_table, audit_schema, audit_table, dml_trigger_enabled
FROM pgaudix.status() WHERE source_table = 'test_pin2';

-- ============================================================
-- Test 76: renaming the source's schema does not move the audit table
-- ============================================================
ALTER SCHEMA test_src RENAME TO test_src2;
INSERT INTO test_src2.test_pin2 VALUES (6, 60);
SELECT audit_operation, id FROM test_aud.test_pin2_audit WHERE id = 6;
SELECT source_schema, source_table, audit_schema, audit_table, dml_trigger_enabled
FROM pgaudix.status() WHERE source_table = 'test_pin2';

-- ============================================================
-- Test 77: renaming the audit schema keeps auditing working
-- ============================================================
ALTER SCHEMA test_aud RENAME TO test_aud2;
INSERT INTO test_src2.test_pin2 VALUES (7, 70);
SELECT audit_operation, id FROM test_aud2.test_pin2_audit WHERE id = 7;
SELECT source_schema, source_table, audit_schema, audit_table, dml_trigger_enabled
FROM pgaudix.status() WHERE source_table = 'test_pin2';
ALTER SCHEMA test_aud2 RENAME TO test_aud;
INSERT INTO test_src2.test_pin2 VALUES (8, 80);
SELECT audit_operation, id FROM test_aud.test_pin2_audit WHERE id = 8;

-- ============================================================
-- Test 78: one audit schema, two sources with the same name
-- ============================================================
CREATE TABLE public.test_pin2 (id int);
SELECT pgaudix.enable('public.test_pin2', audit_schema := 'test_aud');
-- Renaming onto a name whose audit table is taken is refused too
CREATE TABLE public.test_pin3 (id int);
SELECT pgaudix.enable('public.test_pin3', audit_schema := 'test_aud');
ALTER TABLE test_src2.test_pin2 RENAME TO test_pin3;
ALTER TABLE public.test_pin3 RENAME TO test_pin2_x;
ALTER TABLE test_src2.test_pin2 RENAME TO test_pin3;
SELECT source_schema, source_table, audit_schema, audit_table
FROM pgaudix.status() WHERE source_table LIKE 'test\_pin%' ORDER BY 1, 2;
SELECT pgaudix.disable('public.test_pin2_x', drop_data := true);
DROP TABLE public.test_pin2, public.test_pin2_x;

-- ============================================================
-- Test 79: the audit schema is validated
-- ============================================================
CREATE TABLE public.test_pin_bad (id int);
SELECT pgaudix.enable('public.test_pin_bad', audit_schema := 'test_nope');
SELECT pgaudix.enable('public.test_pin_bad', audit_schema := 'pgaudix');
SELECT pgaudix.enable('public.test_pin_bad', audit_schema := 'pg_catalog');
SELECT pgaudix.enable('public.test_pin_bad', audit_schema := 'information_schema');

-- A table owner needs CREATE on the audit schema to put its log there
CREATE ROLE pgaudix_test_pin_owner;
GRANT USAGE ON SCHEMA pgaudix TO pgaudix_test_pin_owner;
GRANT EXECUTE ON FUNCTION pgaudix.enable(regclass, name),
                          pgaudix.disable(regclass, boolean) TO pgaudix_test_pin_owner;
ALTER TABLE public.test_pin_bad OWNER TO pgaudix_test_pin_owner;
SET ROLE pgaudix_test_pin_owner;
SELECT pgaudix.enable('public.test_pin_bad', audit_schema := 'test_aud');
RESET ROLE;
GRANT CREATE ON SCHEMA test_aud TO pgaudix_test_pin_owner;
SET ROLE pgaudix_test_pin_owner;
SELECT pgaudix.enable('public.test_pin_bad', audit_schema := 'test_aud');
SELECT pgaudix.disable('public.test_pin_bad', drop_data := true);
RESET ROLE;

-- The one-argument enable() still works with only its own grant
GRANT USAGE, CREATE ON SCHEMA public TO pgaudix_test_pin_owner;
REVOKE EXECUTE ON FUNCTION pgaudix.enable(regclass, name) FROM pgaudix_test_pin_owner;
GRANT EXECUTE ON FUNCTION pgaudix.enable(regclass) TO pgaudix_test_pin_owner;
SET ROLE pgaudix_test_pin_owner;
SELECT pgaudix.enable('public.test_pin_bad');
SELECT pgaudix.disable('public.test_pin_bad', drop_data := true);
RESET ROLE;
DROP TABLE public.test_pin_bad;
REVOKE ALL ON SCHEMA test_aud, public, pgaudix FROM pgaudix_test_pin_owner;
REVOKE ALL ON FUNCTION pgaudix.enable(regclass), pgaudix.disable(regclass, boolean)
    FROM pgaudix_test_pin_owner;
DROP ROLE pgaudix_test_pin_owner;

-- ============================================================
-- Test 80: disable() and DROP with the audit table in another schema
-- ============================================================
SELECT pgaudix.disable('test_src2.test_pin3');
SELECT count(*) > 0 AS history_kept FROM test_aud.test_pin3_audit;
DROP TABLE test_aud.test_pin3_audit;

SELECT pgaudix.enable('test_src2.test_pin3', audit_schema := 'test_aud');
SELECT pgaudix.disable('test_src2.test_pin3', drop_data := true);
SELECT to_regclass('test_aud.test_pin3_audit') IS NULL AS audit_dropped;

SELECT pgaudix.enable('test_src2.test_pin3', audit_schema := 'test_aud');
DROP TABLE test_src2.test_pin3;
SELECT to_regclass('test_aud.test_pin3_audit') IS NULL AS audit_dropped_with_source;
SELECT count(*) FROM pgaudix.monitored_tables WHERE source_table LIKE 'test\_pin%';

DROP SCHEMA test_src2;
DROP SCHEMA test_aud;

-- ============================================================
-- Test 81: renaming or moving an audit table by hand
-- ============================================================
-- The DML trigger writes to the registered audit table, so DDL sync keeps
-- the audit table where the registration says it is: a renamed audit table
-- gets its name back, and one that follows its source goes back to the
-- source's schema. A pinned audit table may change schema.
CREATE SCHEMA test_hand;
CREATE TABLE public.test_hand_f (id int);
SELECT pgaudix.enable('public.test_hand_f');
ALTER TABLE public.test_hand_f_audit RENAME TO test_hand_f_log;
ALTER TABLE public.test_hand_f_audit SET SCHEMA test_hand;
INSERT INTO public.test_hand_f VALUES (1);
SELECT n.nspname, c.relname
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relname LIKE 'test\_hand\_f\_%' ORDER BY 1, 2;
SELECT audit_operation, id FROM public.test_hand_f_audit;

CREATE SCHEMA test_hand_aud;
CREATE TABLE public.test_hand_p (id int);
SELECT pgaudix.enable('public.test_hand_p', audit_schema := 'test_hand_aud');
ALTER TABLE test_hand_aud.test_hand_p_audit RENAME TO test_hand_p_log;
ALTER TABLE test_hand_aud.test_hand_p_audit SET SCHEMA test_hand;
INSERT INTO public.test_hand_p VALUES (1);
SELECT source_table, audit_schema, audit_table, dml_trigger_enabled
FROM pgaudix.status() WHERE source_table LIKE 'test\_hand\_%' ORDER BY 1;
SELECT audit_operation, id FROM test_hand.test_hand_p_audit;

SELECT pgaudix.disable('public.test_hand_f', drop_data := true);
SELECT pgaudix.disable('public.test_hand_p', drop_data := true);
DROP TABLE public.test_hand_f, public.test_hand_p;
DROP SCHEMA test_hand, test_hand_aud;

-- ============================================================
-- Test 82: ignore_columns skips UPDATEs that change only ignored columns
-- ============================================================
-- The Sipe case: an ORM writes every column on each save and always bumps
-- updated_at / updated_by, so most UPDATEs change nothing else.
CREATE TABLE public.test_ign (
    id         int PRIMARY KEY,
    name       text,
    qty        int,
    updated_at timestamptz,
    updated_by int
);
SELECT pgaudix.enable('public.test_ign', NULL, '{updated_at, updated_by}');
SELECT source_table, ignore_columns FROM pgaudix.monitored_tables WHERE source_table = 'test_ign';

INSERT INTO public.test_ign VALUES (1, 'a', 10, '2026-01-01', 7);
-- 1: only ignored columns changed -> not recorded
UPDATE public.test_ign SET updated_at = '2026-01-02', updated_by = 8 WHERE id = 1;
-- 2: every column assigned, nothing really changed except updated_at -> not recorded
UPDATE public.test_ign SET name = 'a', qty = 10, updated_at = '2026-01-03', updated_by = 8 WHERE id = 1;
-- 3: identical UPDATE -> not recorded
UPDATE public.test_ign SET name = name WHERE id = 1;
-- 4: a compared column changed (with ignored ones) -> recorded with all new values
UPDATE public.test_ign SET name = 'b', updated_at = '2026-01-04' WHERE id = 1;
-- 5: value -> NULL on a compared column -> recorded
UPDATE public.test_ign SET qty = NULL, updated_at = '2026-01-05' WHERE id = 1;
-- 6: NULL -> NULL -> not recorded
UPDATE public.test_ign SET qty = NULL, updated_at = '2026-01-06' WHERE id = 1;
-- 7: NULL -> value -> recorded
UPDATE public.test_ign SET qty = 0, updated_at = '2026-01-07' WHERE id = 1;
-- 8: NULL -> value and value -> NULL on ignored columns -> not recorded
UPDATE public.test_ign SET updated_at = NULL, updated_by = NULL WHERE id = 1;
UPDATE public.test_ign SET updated_at = '2026-01-09' WHERE id = 1;
DELETE FROM public.test_ign WHERE id = 1;

SELECT audit_operation, id, name, qty, updated_at::date, updated_by
FROM public.test_ign_audit ORDER BY audit_id;

-- Multi-row UPDATE: only the rows whose compared columns changed
INSERT INTO public.test_ign VALUES (1, 'a', 1, NULL, NULL), (2, 'b', 2, NULL, NULL), (3, 'c', 3, NULL, NULL);
TRUNCATE public.test_ign_audit;
UPDATE public.test_ign SET qty = CASE id WHEN 2 THEN 20 ELSE qty END, updated_at = '2026-02-01';
SELECT audit_operation, id, qty FROM public.test_ign_audit ORDER BY audit_id;

-- ============================================================
-- Test 83: the default records every UPDATE; '{}' skips only no-op UPDATEs
-- ============================================================
CREATE TABLE public.test_ign_noop (id int PRIMARY KEY, v text, n numeric, j jsonb);
SELECT pgaudix.enable('public.test_ign_noop');
SELECT ignore_columns IS NULL AS filter_off FROM pgaudix.monitored_tables WHERE source_table = 'test_ign_noop';
INSERT INTO public.test_ign_noop VALUES (1, 'x', 1.0, '{"a": 1}');
UPDATE public.test_ign_noop SET v = v;
SELECT count(*) AS u_rows_without_filter FROM public.test_ign_noop_audit WHERE audit_operation = 'U';

SELECT pgaudix.set_ignore_columns('public.test_ign_noop', '{}');
SELECT ignore_columns FROM pgaudix.monitored_tables WHERE source_table = 'test_ign_noop';
TRUNCATE public.test_ign_noop_audit;
UPDATE public.test_ign_noop SET v = 'x', n = 1.0, j = '{"a":1}';   -- same values
UPDATE public.test_ign_noop SET v = NULL;                          -- value -> NULL
UPDATE public.test_ign_noop SET v = NULL;                          -- NULL -> NULL
UPDATE public.test_ign_noop SET v = 'y';                           -- NULL -> value
-- The comparison is binary, not the type's "=": 1.0 = 1.00 but the stored
-- value (and its text form) changed, so it is recorded
UPDATE public.test_ign_noop SET n = 1.00;
-- jsonb normalizes its input: same value, not recorded
UPDATE public.test_ign_noop SET j = '{ "a" : 1 }';
SELECT audit_operation, v, n, j FROM public.test_ign_noop_audit ORDER BY audit_id;

-- Back to NULL: every UPDATE recorded again
SELECT pgaudix.set_ignore_columns('public.test_ign_noop', NULL);
TRUNCATE public.test_ign_noop_audit;
UPDATE public.test_ign_noop SET v = v;
SELECT count(*) AS u_rows_filter_off_again FROM public.test_ign_noop_audit;

SELECT pgaudix.disable('public.test_ign_noop', drop_data := true);
DROP TABLE public.test_ign_noop;

-- ============================================================
-- Test 84: ignore_columns is validated and normalized
-- ============================================================
CREATE TABLE public.test_ign_val (a int, b int, c int);
SELECT pgaudix.enable('public.test_ign_val', NULL, '{nope}');
SELECT pgaudix.enable('public.test_ign_val', NULL, ARRAY['a', NULL]::name[]);
SELECT pgaudix.enable('public.test_ign_val', NULL, '{ctid}');
SELECT pgaudix.enable('public.test_ign_val', NULL, '{{a, b}}');
SELECT count(*) AS not_enabled FROM pgaudix.monitored_tables WHERE source_table = 'test_ign_val';
SELECT to_regclass('public.test_ign_val_audit') IS NULL AS no_audit_table;
-- Duplicates removed, column order kept
SELECT pgaudix.enable(target_table => 'public.test_ign_val', audit_schema => NULL,
                      ignore_columns => '{c, a, c}');
SELECT ignore_columns FROM pgaudix.monitored_tables WHERE source_table = 'test_ign_val';
SELECT pgaudix.set_ignore_columns('public.test_ign_val', '{nope}');
SELECT ignore_columns FROM pgaudix.monitored_tables WHERE source_table = 'test_ign_val';
-- Every column ignored: no UPDATE is recorded, INSERT / DELETE still are
SELECT pgaudix.set_ignore_columns('public.test_ign_val', '{a, b, c}');
INSERT INTO public.test_ign_val VALUES (1, 2, 3);
UPDATE public.test_ign_val SET a = 10, b = 20, c = 30;
DELETE FROM public.test_ign_val;
SELECT audit_operation, a, b, c FROM public.test_ign_val_audit ORDER BY audit_id;
-- Not monitored
CREATE TABLE public.test_ign_unmon (a int);
SELECT pgaudix.set_ignore_columns('public.test_ign_unmon', '{a}');
DROP TABLE public.test_ign_unmon;

-- Only the table owner (or a superuser) may change the filter
CREATE ROLE pgaudix_test_ign_other;
GRANT USAGE ON SCHEMA pgaudix TO pgaudix_test_ign_other;
SET ROLE pgaudix_test_ign_other;
SELECT pgaudix.set_ignore_columns('public.test_ign_val', NULL);
RESET ROLE;
GRANT EXECUTE ON FUNCTION pgaudix.set_ignore_columns(regclass, name[]) TO pgaudix_test_ign_other;
SET ROLE pgaudix_test_ign_other;
SELECT pgaudix.set_ignore_columns('public.test_ign_val', NULL);
RESET ROLE;
ALTER TABLE public.test_ign_val OWNER TO pgaudix_test_ign_other;
SET ROLE pgaudix_test_ign_other;
SELECT pgaudix.set_ignore_columns('public.test_ign_val', NULL);
RESET ROLE;
SELECT ignore_columns IS NULL AS filter_off FROM pgaudix.monitored_tables WHERE source_table = 'test_ign_val';
SELECT has_function_privilege('public', 'pgaudix.set_ignore_columns(regclass, name[])', 'EXECUTE') AS public_set,
       has_function_privilege('public', 'pgaudix.enable(regclass, name, name[])', 'EXECUTE') AS public_enable;

SELECT pgaudix.disable('public.test_ign_val', drop_data := true);
DROP TABLE public.test_ign_val;
REVOKE ALL ON FUNCTION pgaudix.set_ignore_columns(regclass, name[]) FROM pgaudix_test_ign_other;
REVOKE ALL ON SCHEMA pgaudix FROM pgaudix_test_ign_other;
DROP ROLE pgaudix_test_ign_other;

-- ============================================================
-- Test 85: set_ignore_columns() takes effect at once and rolls back
-- ============================================================
-- The filter is cached with the plan; set_ignore_columns() invalidates it.
-- Verified ad hoc with dblink (pg_regress drives a single session):
--  * another session picks up a committed change, also inside a REPEATABLE
--    READ transaction that rebuilds its entry (the registry is read with the
--    latest snapshot);
--  * an invalidation that arrives while a backend is building its entry (it
--    read the registry, then waited for a lock on the audit table while
--    set_ignore_columns() committed) is not lost: the next UPDATE rebuilds;
--  * set_ignore_columns() in a REPEATABLE READ transaction rejects a column
--    renamed by a transaction that committed after its snapshot;
--  * enable() with a filter does not deadlock against set_ignore_columns()
--    followed by an ALTER TABLE of the table being enabled.
--  * DDL sync re-reads the list under a row lock: an ALTER in a REPEATABLE
--    READ transaction whose snapshot predates a committed
--    set_ignore_columns() fails with a serialization error instead of
--    leaving a dropped / renamed name in the list; READ COMMITTED updates
--    the committed list.
INSERT INTO public.test_ign VALUES (4, 'd', 4, NULL, NULL);
TRUNCATE public.test_ign_audit;
UPDATE public.test_ign SET updated_at = '2026-03-01' WHERE id = 4;   -- cached: skipped
BEGIN;
SELECT pgaudix.set_ignore_columns('public.test_ign', '{updated_by}');
UPDATE public.test_ign SET updated_at = '2026-03-02' WHERE id = 4;   -- recorded
ROLLBACK;
UPDATE public.test_ign SET updated_at = '2026-03-03' WHERE id = 4;   -- skipped again
SELECT audit_operation, id, updated_at::date FROM public.test_ign_audit ORDER BY audit_id;

-- ============================================================
-- Test 86: DDL sync keeps ignore_columns in step
-- ============================================================
TRUNCATE public.test_ign_audit;
-- RENAME COLUMN: still ignored under the new name
ALTER TABLE public.test_ign RENAME COLUMN updated_at TO changed_at;
SELECT ignore_columns FROM pgaudix.monitored_tables WHERE source_table = 'test_ign';
UPDATE public.test_ign SET changed_at = '2026-04-01' WHERE id = 4;    -- skipped
-- Swapping two names (one ignored, one not) keeps each column's role
ALTER TABLE public.test_ign RENAME COLUMN name TO tmp;
ALTER TABLE public.test_ign RENAME COLUMN updated_by TO name;
ALTER TABLE public.test_ign RENAME COLUMN tmp TO updated_by;
SELECT ignore_columns FROM pgaudix.monitored_tables WHERE source_table = 'test_ign';
UPDATE public.test_ign SET name = 99 WHERE id = 4;                    -- ignored (was updated_by)
UPDATE public.test_ign SET updated_by = 'e' WHERE id = 4;             -- recorded (was name)
-- Type change of an ignored column: still ignored
ALTER TABLE public.test_ign ALTER COLUMN name TYPE bigint;
UPDATE public.test_ign SET name = 100 WHERE id = 4;                   -- skipped
-- RENAME TABLE (new trigger argument): the filter follows
ALTER TABLE public.test_ign RENAME TO test_ign2;
SELECT source_table, ignore_columns FROM pgaudix.monitored_tables WHERE source_table = 'test_ign2';
UPDATE public.test_ign2 SET changed_at = '2026-04-02' WHERE id = 4;   -- skipped
-- DROP COLUMN: leaves the list; a column re-added with that name is compared
ALTER TABLE public.test_ign2 DROP COLUMN name;
SELECT ignore_columns FROM pgaudix.monitored_tables WHERE source_table = 'test_ign2';
ALTER TABLE public.test_ign2 ADD COLUMN name bigint;
UPDATE public.test_ign2 SET name = 1 WHERE id = 4;                    -- recorded
-- Dropping the last ignored column leaves '{}': no-op UPDATEs stay filtered
ALTER TABLE public.test_ign2 DROP COLUMN changed_at;
SELECT ignore_columns FROM pgaudix.monitored_tables WHERE source_table = 'test_ign2';
UPDATE public.test_ign2 SET qty = qty WHERE id = 4;                   -- skipped
UPDATE public.test_ign2 SET qty = 5 WHERE id = 4;                     -- recorded
SELECT audit_operation, id, updated_by, qty, name FROM public.test_ign2_audit ORDER BY audit_id;

SELECT pgaudix.disable('public.test_ign2', drop_data := true);
DROP TABLE public.test_ign2;

-- ============================================================
-- Test 87: TOASTed and compressed values are compared by content
-- ============================================================
CREATE TABLE public.test_ign_toast (id int PRIMARY KEY, big text, small text, b bytea, touched int);
ALTER TABLE public.test_ign_toast ALTER COLUMN b SET STORAGE EXTERNAL;
SELECT pgaudix.enable('public.test_ign_toast', NULL, '{touched}');
-- big: incompressible, stored out of line; small: short varlena header;
-- b: out of line, uncompressed
INSERT INTO public.test_ign_toast
SELECT 1, string_agg(md5(g::text), ''), 'tiny', decode(repeat('ab', 5000), 'hex'), 0
FROM generate_series(1, 2000) g;
SELECT pg_relation_size(reltoastrelid) > 0 AS stored_out_of_line FROM pg_class WHERE oid = 'public.test_ign_toast'::regclass;
TRUNCATE public.test_ign_toast_audit;
-- untouched TOAST columns (same pointer)
UPDATE public.test_ign_toast SET touched = 1;
-- same content written again (new TOAST value, fetched and compared)
UPDATE public.test_ign_toast SET big = (SELECT string_agg(md5(g::text), '') FROM generate_series(1, 2000) g),
                                small = 'tin' || 'y', b = decode(repeat('ab', 5000), 'hex'), touched = 2;
-- compressible value replaced by the same value
UPDATE public.test_ign_toast SET big = repeat('x', 100000), touched = 3;
UPDATE public.test_ign_toast SET big = repeat('x', 100000), touched = 4;
-- last byte differs
UPDATE public.test_ign_toast SET big = repeat('x', 99999) || 'y', touched = 5;
UPDATE public.test_ign_toast SET b = decode(repeat('ab', 4999) || 'ac', 'hex'), touched = 6;
SELECT audit_operation, touched, octet_length(big) AS big_len, right(big, 1) AS big_last,
       right(encode(b, 'hex'), 2) AS b_last
FROM public.test_ign_toast_audit ORDER BY audit_id;
SELECT pgaudix.disable('public.test_ign_toast', drop_data := true);
DROP TABLE public.test_ign_toast;

-- ============================================================
-- Test 88: other types, domains and a pinned audit schema
-- ============================================================
CREATE DOMAIN public.test_ign_dom AS text CHECK (VALUE <> '');
CREATE SCHEMA test_ign_aud;
CREATE TABLE public.test_ign_types (
    id int, f float8, a int[], d public.test_ign_dom, c char(3), t timestamptz, u uuid, x int
);
SELECT pgaudix.enable('public.test_ign_types', 'test_ign_aud', '{x}');
INSERT INTO public.test_ign_types
VALUES (1, 1.5, '{1,2}', 'dom', 'ab', '2026-01-01', '00000000-0000-0000-0000-000000000001', 0);
UPDATE public.test_ign_types SET f = 1.5, a = '{1,2}', d = 'dom', c = 'ab ', t = '2026-01-01',
                                u = '00000000-0000-0000-0000-000000000001', x = 1;   -- skipped
UPDATE public.test_ign_types SET a = '{1,2,NULL}', x = 2;                          -- recorded
UPDATE public.test_ign_types SET f = 'NaN', x = 3;                                 -- recorded
UPDATE public.test_ign_types SET f = 'NaN', x = 4;                                 -- skipped
UPDATE public.test_ign_types SET d = 'dom2', x = 5;                                -- recorded
SELECT audit_operation, f, a, d, x FROM test_ign_aud.test_ign_types_audit ORDER BY audit_id;
SELECT pgaudix.disable('public.test_ign_types', drop_data := true);
DROP TABLE public.test_ign_types;
DROP DOMAIN public.test_ign_dom;
DROP SCHEMA test_ign_aud;

-- ============================================================
-- Test 89: a nested UPDATE fired from an audit INSERT honours the filter
-- ============================================================
-- A user trigger on the audit table updates the audited source: the nested
-- trigger call finds the cached plan in use and works on a private copy,
-- which must carry the same filter.
CREATE TABLE public.test_ign_nest (id int PRIMARY KEY, v int, stamp int);
SELECT pgaudix.enable('public.test_ign_nest', NULL, '{stamp}');
CREATE FUNCTION public.test_ign_nest_fn() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.audit_operation = 'I' THEN
        -- invalidate the source's plan while it is executing
        ANALYZE public.test_ign_nest;
        UPDATE public.test_ign_nest SET stamp = 42 WHERE id = NEW.id;   -- skipped
        UPDATE public.test_ign_nest SET v = v + 1 WHERE id = NEW.id;    -- recorded
    END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER test_ign_nest_tr AFTER INSERT ON public.test_ign_nest_audit
    FOR EACH ROW EXECUTE FUNCTION public.test_ign_nest_fn();
INSERT INTO public.test_ign_nest VALUES (1, 1, 0);
SELECT audit_operation, id, v, stamp FROM public.test_ign_nest_audit ORDER BY audit_id;
SELECT pgaudix.disable('public.test_ign_nest', drop_data := true);
DROP TABLE public.test_ign_nest;
DROP FUNCTION public.test_ign_nest_fn();

-- ============================================================
-- Test 90: a column dropped without ALTER TABLE leaves ignore_columns
-- ============================================================
-- DROP TYPE ... CASCADE drops the column from the source (and the audit
-- table) with no ALTER TABLE event; the name stayed in the list, so a new
-- column of that name, or one renamed onto it, was silently ignored.
CREATE TYPE public.test_ign_mood AS ENUM ('a', 'b');
CREATE TABLE public.test_ign_cascade (id int, v int, m public.test_ign_mood, c int);
SELECT pgaudix.enable('public.test_ign_cascade', NULL, '{m}');
INSERT INTO public.test_ign_cascade VALUES (1, 1, 'a', 1);
DROP TYPE public.test_ign_mood CASCADE;
SELECT ignore_columns FROM pgaudix.monitored_tables WHERE source_table = 'test_ign_cascade';
ALTER TABLE public.test_ign_cascade ADD COLUMN m int;
UPDATE public.test_ign_cascade SET m = 42;                 -- recorded
ALTER TABLE public.test_ign_cascade DROP COLUMN m;
-- A column renamed onto the freed name is compared too
CREATE TYPE public.test_ign_mood AS ENUM ('a', 'b');
ALTER TABLE public.test_ign_cascade ADD COLUMN m public.test_ign_mood;
SELECT pgaudix.set_ignore_columns('public.test_ign_cascade', '{m}');
DROP TYPE public.test_ign_mood CASCADE;
ALTER TABLE public.test_ign_cascade RENAME COLUMN c TO m;
UPDATE public.test_ign_cascade SET m = 5;                  -- recorded
SELECT audit_operation, id, v, m FROM public.test_ign_cascade_audit ORDER BY audit_id;
SELECT pgaudix.disable('public.test_ign_cascade', drop_data := true);
DROP TABLE public.test_ign_cascade;

-- ============================================================
-- Test 91: typed tables follow ALTER TYPE ... CASCADE
-- ============================================================
-- The columns of a typed table (CREATE TABLE ... OF type) change through
-- ALTER TYPE ... CASCADE, which is not an ALTER TABLE: the audit table was
-- not synced (DML failed after a RENAME ATTRIBUTE) and neither was the
-- UPDATE filter.
CREATE TYPE public.test_ign_rowt AS (id int, v int, note text);
CREATE TABLE public.test_ign_typed OF public.test_ign_rowt;
SELECT pgaudix.enable('public.test_ign_typed', NULL, '{note}');
INSERT INTO public.test_ign_typed VALUES (1, 1, 'x');
ALTER TYPE public.test_ign_rowt RENAME ATTRIBUTE note TO memo CASCADE;
SELECT ignore_columns FROM pgaudix.monitored_tables WHERE source_table = 'test_ign_typed';
UPDATE public.test_ign_typed SET memo = 'y';               -- ignored
ALTER TYPE public.test_ign_rowt ADD ATTRIBUTE qty int CASCADE;
ALTER TYPE public.test_ign_rowt ALTER ATTRIBUTE v TYPE bigint CASCADE;
UPDATE public.test_ign_typed SET qty = 3, v = 2;           -- recorded
ALTER TYPE public.test_ign_rowt DROP ATTRIBUTE memo CASCADE;
ALTER TYPE public.test_ign_rowt ADD ATTRIBUTE note text CASCADE;
SELECT ignore_columns FROM pgaudix.monitored_tables WHERE source_table = 'test_ign_typed';
UPDATE public.test_ign_typed SET note = 'z';               -- recorded
SELECT column_name, data_type FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_ign_typed_audit'
  AND column_name NOT LIKE 'audit\_%' ORDER BY ordinal_position;
SELECT audit_operation, id, v, qty, note FROM public.test_ign_typed_audit ORDER BY audit_id;
SELECT pgaudix.disable('public.test_ign_typed', drop_data := true);
DROP TABLE public.test_ign_typed;
DROP TYPE public.test_ign_rowt;

-- ============================================================
-- Test 92: ignore_columns stays right when the audit table disagrees
-- ============================================================
-- The list was updated with the audit table's column names. After a mirrored
-- column was renamed by hand (ddl_sync() only warns), a DROP / RENAME of
-- the source column left its old name in the list, and a column added later
-- with that name was silently ignored. Names that are no longer columns of
-- the source now leave the list (c2 is no longer ignored either: recording
-- too much is the safe side once the audit table was altered by hand).
CREATE TABLE public.test_ign_hand (id int, a int, b int, c int);
SELECT pgaudix.enable('public.test_ign_hand', NULL, '{b, c}');
ALTER TABLE public.test_ign_hand_audit RENAME COLUMN b TO b_x;
ALTER TABLE public.test_ign_hand_audit RENAME COLUMN c TO c_x;
-- The first DDL on the source renames the column whose mirror was renamed:
-- the rename is seen as c_x -> c2, which says nothing about "c"
ALTER TABLE public.test_ign_hand RENAME COLUMN c TO c2;
ALTER TABLE public.test_ign_hand DROP COLUMN b;
SELECT ignore_columns FROM pgaudix.monitored_tables WHERE source_table = 'test_ign_hand';
ALTER TABLE public.test_ign_hand ADD COLUMN b int, ADD COLUMN c int;
INSERT INTO public.test_ign_hand (id, a) VALUES (1, 0);
UPDATE public.test_ign_hand SET b = 42;                   -- recorded
UPDATE public.test_ign_hand SET c = 43;                   -- recorded
SELECT audit_operation, id, a, b, c FROM public.test_ign_hand_audit ORDER BY audit_id;
SELECT pgaudix.disable('public.test_ign_hand', drop_data := true);
DROP TABLE public.test_ign_hand;

-- ============================================================
-- Test 93: DDL on a table issued with another command tag is synced
-- ============================================================
-- ALTER VIEW / FOREIGN TABLE / MATERIALIZED VIEW ... RENAME COLUMN and
-- ALTER INDEX ... RENAME TO also work on a plain table, under their own
-- command tags: the audit table was not synced and DML failed.
CREATE TABLE public.test_tags (id int, a int, b int);
SELECT pgaudix.enable('public.test_tags', NULL, '{b}');
ALTER VIEW public.test_tags RENAME COLUMN a TO a1;
ALTER FOREIGN TABLE public.test_tags RENAME COLUMN a1 TO a2;
ALTER MATERIALIZED VIEW public.test_tags RENAME COLUMN b TO b2;
ALTER INDEX public.test_tags RENAME TO test_tags2;
SELECT source_table, audit_table, ignore_columns FROM pgaudix.monitored_tables
WHERE source_table LIKE 'test\_tags%';
INSERT INTO public.test_tags2 VALUES (1, 1, 1);
UPDATE public.test_tags2 SET b2 = 2;                      -- ignored
UPDATE public.test_tags2 SET a2 = 2;                      -- recorded
SELECT audit_operation, id, a2, b2 FROM public.test_tags2_audit ORDER BY audit_id;
SELECT pgaudix.disable('public.test_tags2', drop_data := true);
DROP TABLE public.test_tags2;

-- ============================================================
-- Test 94: DROP DOMAIN / COLLATION / FUNCTION ... CASCADE drops the mirror
-- ============================================================
-- The mirror of a domain column has the domain's base type, and mirrors
-- carry no collation and no generation expression, so DROP DOMAIN /
-- COLLATION / FUNCTION ... CASCADE dropped the source column and left its
-- mirror live. With no ALTER TABLE event nothing dropped it, and a
-- pg_dump/restore taken before the next DDL on the table restored an audit
-- table with more columns than the source: the mirrors after it no longer
-- lined up with their columns (see test 95 for what the DDL sync then did).
-- Verified ad hoc with pg_dump / pg_restore (-j 1 and -j 4) after the same
-- drops: the audit table is restored in line with its source, and later
-- DDL syncs it; the same with a database updated from 1.2.0 before the
-- dump (the update drops those mirrors, see pgaudix_upgrade.sql).
CREATE DOMAIN public.test_casc_dom AS int;
CREATE COLLATION public.test_casc_coll FROM "C";
CREATE FUNCTION public.test_casc_twice(int) RETURNS int
    IMMUTABLE LANGUAGE sql AS 'SELECT $1 * 2';
CREATE TABLE public.test_casc (
    id   int,
    d    public.test_casc_dom,
    c    text COLLATE public.test_casc_coll,
    g    int GENERATED ALWAYS AS (public.test_casc_twice(id)) STORED,
    note text
);
SELECT pgaudix.enable('public.test_casc', NULL, '{d, c, g}');
INSERT INTO public.test_casc (id, d, c, note) VALUES (1, 42, 'x', 'first');
DROP DOMAIN public.test_casc_dom CASCADE;
DROP COLLATION public.test_casc_coll CASCADE;
DROP FUNCTION public.test_casc_twice(int) CASCADE;
-- Live columns of the source and of the audit table, by source attnum
SELECT coalesce(s.attnum, a.slot) AS attnum, s.attname AS source_column, a.attname AS mirror
FROM (SELECT attnum, attname FROM pg_attribute
      WHERE attrelid = 'public.test_casc'::regclass AND attnum > 0 AND NOT attisdropped) s
FULL JOIN (SELECT aud.attnum - off.attnum AS slot, aud.attname
           FROM pg_attribute aud
           JOIN pg_attribute off ON off.attrelid = aud.attrelid AND off.attname = 'audit_app_user_ip'
           WHERE aud.attrelid = 'public.test_casc_audit'::regclass
             AND aud.attnum > off.attnum AND NOT aud.attisdropped) a
  ON a.slot = s.attnum
ORDER BY 1;
SELECT ignore_columns FROM pgaudix.monitored_tables WHERE source_table = 'test_casc';
-- The table is still audited, and a column added later lands on its slot
INSERT INTO public.test_casc (id, note) VALUES (2, 'second');
ALTER TABLE public.test_casc ADD COLUMN d int;
UPDATE public.test_casc SET d = 7 WHERE id = 2;
SELECT audit_operation, id, note, d FROM public.test_casc_audit ORDER BY audit_id;
SELECT pgaudix.disable('public.test_casc', drop_data := true);
DROP TABLE public.test_casc;

-- ============================================================
-- Test 95: an audit table restored out of alignment keeps its history
-- ============================================================
-- A dump taken with pgaudix older than 1.2.1 after a DROP ... CASCADE like
-- test 94's (and before any other DDL on the table) holds the audit table
-- with the dropped column's mirror: restored, every source column after it
-- sits one attnum lower than its mirror. The first DDL sync, pg_restore's
-- own ALTER TABLE ... ENABLE ALWAYS TRIGGER, then dropped the mirror that
-- ended past the source's last column and renamed the dropped column's
-- mirror onto its name: the history of "note" was lost, and the values of
-- "gone" showed up as "note". Now the DML trigger is refused
-- (trigger_check()), and the audit table is left for a rebuild. Simulated
-- the way a restore leaves it: the source re-created without the dropped
-- column (the guard row keeps ddl_sync() and drop_cleanup() out
-- meanwhile), then each trigger with its ENABLE ALWAYS in one transaction,
-- as pg_restore sends them. Verified ad hoc with pg_restore (-j 1 and -j 4)
-- of a dump taken under 1.2.0: this error is reported for the table and
-- the rest of the restore goes on; the rebuild below works on the result.
CREATE TABLE public.test_misal (id int, gone int, note text);
SELECT pgaudix.enable('public.test_misal');
INSERT INTO public.test_misal VALUES (1, 42, 'first');
INSERT INTO pgaudix.ddl_guard VALUES (pg_backend_pid());
DROP TABLE public.test_misal;
CREATE TABLE public.test_misal (id int, note text);
INSERT INTO public.test_misal VALUES (1, 'first');
DELETE FROM pgaudix.ddl_guard WHERE pid = pg_backend_pid();
BEGIN;
CREATE TRIGGER pgaudix_audit_trigger AFTER INSERT OR UPDATE OR DELETE ON public.test_misal
    FOR EACH ROW EXECUTE FUNCTION pgaudix.audit_trigger('"public"."test_misal_audit"');
ALTER TABLE public.test_misal ENABLE ALWAYS TRIGGER pgaudix_audit_trigger;
COMMIT;
BEGIN;
CREATE TRIGGER pgaudix_truncate_trigger AFTER TRUNCATE ON public.test_misal
    FOR EACH STATEMENT EXECUTE FUNCTION pgaudix.truncate_trigger('public', 'test_misal_audit');
ALTER TABLE public.test_misal ENABLE ALWAYS TRIGGER pgaudix_truncate_trigger;
COMMIT;
-- The table is not audited, and its audit table is as it was dumped
SELECT dml_trigger_exists, truncate_trigger_exists
FROM pgaudix.status() WHERE source_table = 'test_misal';
SELECT audit_operation,
       to_jsonb(a) - ARRAY(SELECT unnest(pgaudix.reserved_columns())::text) AS mirrors
FROM public.test_misal_audit a ORDER BY audit_id;
-- Rebuilt as the message says, the old log kept aside
SELECT pgaudix.disable('public.test_misal');
ALTER TABLE public.test_misal_audit RENAME TO test_misal_audit_old;
SELECT pgaudix.enable('public.test_misal');
INSERT INTO public.test_misal VALUES (2, 'second');
ALTER TABLE public.test_misal ADD COLUMN extra int;
UPDATE public.test_misal SET extra = 1 WHERE id = 2;
SELECT audit_operation, id, note, extra FROM public.test_misal_audit ORDER BY audit_id;
SELECT audit_operation,
       to_jsonb(a) - ARRAY(SELECT unnest(pgaudix.reserved_columns())::text) AS mirrors
FROM public.test_misal_audit_old a ORDER BY audit_id;
SELECT pgaudix.disable('public.test_misal', drop_data := true);
DROP TABLE public.test_misal, public.test_misal_audit_old;

-- ============================================================
-- Test 96: the same audit table restored by psql from a plain-text dump
-- ============================================================
-- psql runs a plain-text dump one statement at a time, so refusing the
-- ENABLE ALWAYS was not enough: the DML trigger was already created, and
-- the table stayed audited over its audit table out of alignment. Its DDL
-- could not be refused for long: once a column is added, renamed or
-- dropped, nothing shows the audit table out of alignment any more, and a
-- RENAME COLUMN of "note" dropped the history of "note" and showed the
-- values of "gone" under the new name. Now the CREATE TRIGGER itself is
-- refused, as in test 95: the table is unaudited, and its DDL leaves its
-- audit table alone. Simulated like test 95, one statement at a time;
-- verified ad hoc with a plain-text dump (pg_dump -Fp) of a database under
-- 1.2.0 run by psql.
CREATE DOMAIN public.test_misal2_dom AS text;
CREATE TABLE public.test_misal2 (id int, gone int, note public.test_misal2_dom);
SELECT pgaudix.enable('public.test_misal2');
INSERT INTO public.test_misal2 VALUES (1, 42, 'first');
INSERT INTO pgaudix.ddl_guard VALUES (pg_backend_pid());
DROP TABLE public.test_misal2;
CREATE TABLE public.test_misal2 (id int, note public.test_misal2_dom);
INSERT INTO public.test_misal2 VALUES (1, 'first');
DELETE FROM pgaudix.ddl_guard WHERE pid = pg_backend_pid();
CREATE TRIGGER pgaudix_audit_trigger AFTER INSERT OR UPDATE OR DELETE ON public.test_misal2
    FOR EACH ROW EXECUTE FUNCTION pgaudix.audit_trigger('"public"."test_misal2_audit"');
ALTER TABLE public.test_misal2 ENABLE ALWAYS TRIGGER pgaudix_audit_trigger;
CREATE TRIGGER pgaudix_truncate_trigger AFTER TRUNCATE ON public.test_misal2
    FOR EACH STATEMENT EXECUTE FUNCTION pgaudix.truncate_trigger('public', 'test_misal2_audit');
ALTER TABLE public.test_misal2 ENABLE ALWAYS TRIGGER pgaudix_truncate_trigger;
SELECT tgname, tgenabled FROM pg_trigger
WHERE tgrelid = 'public.test_misal2'::regclass AND NOT tgisinternal ORDER BY 1;
-- Not audited; its DDL, a DROP ... CASCADE included, leaves the audit table
-- as it was dumped
INSERT INTO public.test_misal2 VALUES (2, 'second');
ALTER TABLE public.test_misal2 RENAME COLUMN note TO note2;
ALTER TABLE public.test_misal2 ADD COLUMN extra int;
DROP DOMAIN public.test_misal2_dom CASCADE;
SELECT audit_operation,
       to_jsonb(a) - ARRAY(SELECT unnest(pgaudix.reserved_columns())::text) AS mirrors
FROM public.test_misal2_audit a ORDER BY audit_id;
-- Rebuilt as the message says, the old log kept aside
SELECT pgaudix.disable('public.test_misal2');
ALTER TABLE public.test_misal2_audit RENAME TO test_misal2_audit_old;
SELECT pgaudix.enable('public.test_misal2');
INSERT INTO public.test_misal2 VALUES (3, 7);
SELECT audit_operation,
       to_jsonb(a) - ARRAY(SELECT unnest(pgaudix.reserved_columns())::text) AS mirrors
FROM public.test_misal2_audit a ORDER BY audit_id;
SELECT audit_operation,
       to_jsonb(a) - ARRAY(SELECT unnest(pgaudix.reserved_columns())::text) AS mirrors
FROM public.test_misal2_audit_old a ORDER BY audit_id;
SELECT pgaudix.disable('public.test_misal2', drop_data := true);
DROP TABLE public.test_misal2, public.test_misal2_audit_old;

-- ============================================================
-- Test 97: set_ignore_columns() on a NULL or missing table
-- ============================================================
-- The table's name went into LOCK TABLE as text: a NULL (or an OID with no
-- relation) left a syntax error. Now it fails like enable() and disable().
SELECT pgaudix.set_ignore_columns(NULL, '{a}');
SELECT pgaudix.set_ignore_columns(0, NULL);

-- ============================================================
-- Test 98: a restore with the audit table in its own schema
-- ============================================================
-- Tests 98 to 101 repeat tests 36, 94, 95 and 67 with the audit table in a
-- schema of its own, named audit (pgaudix.enable(table, 'audit')). After a
-- restore the registry is healed by name in the registered audit schema;
-- until then the DML trigger, which names its audit table, keeps
-- recording. Verified ad hoc with real dumps of three tables audited into
-- schema audit (an UPDATE filter, a domain column, a column dropped from
-- the middle, a source renamed and moved to another schema): pg_restore
-- -j 1, -j 4 and a plain-text dump run by psql give the same registry
-- (audit schema and filter kept, OIDs healed) and history, and DML and
-- DDL afterwards leave every audit table in schema audit. pg_restore -j 16
-- of 400 tables audited into schema audit: 1.2.0 deadlocked in 2 restores
-- of 2, 1.2.2 restored 10 of 10 whole.
CREATE SCHEMA audit;
CREATE TABLE public.test_audsch (id int, v text);
SELECT pgaudix.enable('public.test_audsch', 'audit');

-- Simulate a logical restore: every relation got a new OID
UPDATE pgaudix.monitored_tables
SET source_oid = 4294967295, audit_oid = 4294967294
WHERE source_table = 'test_audsch';
INSERT INTO public.test_audsch VALUES (1, 'a');

-- DDL sync heals the registry by name, in schema audit
ALTER TABLE public.test_audsch ADD COLUMN w int;
INSERT INTO public.test_audsch VALUES (2, 'b', 3);
SELECT audit_operation, id, v, w FROM audit.test_audsch_audit ORDER BY audit_id;
SELECT source_oid = 'public.test_audsch'::regclass      AS source_oid_healed,
       audit_oid = 'audit.test_audsch_audit'::regclass AS audit_oid_healed,
       audit_schema, audit_schema_pinned
FROM pgaudix.monitored_tables WHERE source_table = 'test_audsch';

-- Moved and renamed after the restore, the source keeps its log in schema audit
CREATE SCHEMA test_audsch_src;
ALTER TABLE public.test_audsch SET SCHEMA test_audsch_src;
ALTER TABLE test_audsch_src.test_audsch RENAME TO test_audsch2;
INSERT INTO test_audsch_src.test_audsch2 VALUES (3, 'c', 4);
SELECT n.nspname, c.relname
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relname LIKE 'test\_audsch%' AND c.relkind = 'r' ORDER BY 1, 2;
SELECT audit_operation, id FROM audit.test_audsch2_audit ORDER BY audit_id;

-- status() resolves stale OIDs by name too
UPDATE pgaudix.monitored_tables
SET source_oid = 4294967295, audit_oid = NULL
WHERE source_table = 'test_audsch2';
SELECT source_schema, source_table, audit_schema, audit_table,
       audit_table_exists, dml_trigger_enabled
FROM pgaudix.status() WHERE source_table = 'test_audsch2';

-- disable() heals too, and drops the audit table in schema audit
SELECT pgaudix.disable('test_audsch_src.test_audsch2', drop_data := true);
SELECT to_regclass('audit.test_audsch2_audit') IS NULL AS audit_dropped;
SELECT count(*) AS registry_rows_left
FROM pgaudix.monitored_tables WHERE source_table = 'test_audsch2';
DROP TABLE test_audsch_src.test_audsch2;
DROP SCHEMA test_audsch_src;

-- drop_cleanup matches by name when the stored OID is stale
CREATE TABLE public.test_audsch3 (id int);
SELECT pgaudix.enable('public.test_audsch3', 'audit');
UPDATE pgaudix.monitored_tables
SET source_oid = 4294967295
WHERE source_table = 'test_audsch3';
DROP TABLE public.test_audsch3;
SELECT count(*) AS orphan_rows
FROM pgaudix.monitored_tables WHERE source_table = 'test_audsch3';
SELECT to_regclass('audit.test_audsch3_audit') IS NULL AS audit_dropped_with_source;

-- ============================================================
-- Test 99: DROP ... CASCADE with the audit table in its own schema
-- ============================================================
-- Test 94 again: the mirrors of the columns dropped this way are dropped
-- from the audit table in schema audit. Verified ad hoc with pg_restore
-- (-j 1 and -j 4) and psql: a dump taken under 1.2.2, or under 1.2.0
-- updated before the dump, restores that audit table in line with its
-- source.
CREATE DOMAIN public.test_audcasc_dom AS int;
CREATE COLLATION public.test_audcasc_coll FROM "C";
CREATE FUNCTION public.test_audcasc_twice(int) RETURNS int
    IMMUTABLE LANGUAGE sql AS 'SELECT $1 * 2';
CREATE TABLE public.test_audcasc (
    id   int,
    d    public.test_audcasc_dom,
    c    text COLLATE public.test_audcasc_coll,
    g    int GENERATED ALWAYS AS (public.test_audcasc_twice(id)) STORED,
    note text
);
SELECT pgaudix.enable('public.test_audcasc', 'audit', '{d, c, g}');
INSERT INTO public.test_audcasc (id, d, c, note) VALUES (1, 42, 'x', 'first');
DROP DOMAIN public.test_audcasc_dom CASCADE;
DROP COLLATION public.test_audcasc_coll CASCADE;
DROP FUNCTION public.test_audcasc_twice(int) CASCADE;
-- Live columns of the source and of the audit table, by source attnum
SELECT coalesce(s.attnum, a.slot) AS attnum, s.attname AS source_column, a.attname AS mirror
FROM (SELECT attnum, attname FROM pg_attribute
      WHERE attrelid = 'public.test_audcasc'::regclass AND attnum > 0 AND NOT attisdropped) s
FULL JOIN (SELECT aud.attnum - off.attnum AS slot, aud.attname
           FROM pg_attribute aud
           JOIN pg_attribute off ON off.attrelid = aud.attrelid AND off.attname = 'audit_app_user_ip'
           WHERE aud.attrelid = 'audit.test_audcasc_audit'::regclass
             AND aud.attnum > off.attnum AND NOT aud.attisdropped) a
  ON a.slot = s.attnum
ORDER BY 1;
SELECT ignore_columns FROM pgaudix.monitored_tables WHERE source_table = 'test_audcasc';
-- The table is still audited, and a column added later lands on its slot
INSERT INTO public.test_audcasc (id, note) VALUES (2, 'second');
ALTER TABLE public.test_audcasc ADD COLUMN d int;
UPDATE public.test_audcasc SET d = 7 WHERE id = 2;
SELECT audit_operation, id, note, d FROM audit.test_audcasc_audit ORDER BY audit_id;
SELECT pgaudix.disable('public.test_audcasc', drop_data := true);
DROP TABLE public.test_audcasc;

-- ============================================================
-- Test 100: an audit table in its own schema restored out of alignment
-- ============================================================
-- Test 95 again. The error gives the enable() call that registers the
-- table as it was, with its audit schema and its UPDATE filter. Up to
-- 1.2.1 it gave only the table: enable() then put the new audit table next
-- to the source, and recorded every UPDATE. Verified ad hoc with
-- pg_restore (-j 1 and -j 4) and psql of a dump taken under 1.2.0: the
-- calls the error gives, run as given, rebuild the audit table in schema
-- audit with its filter, and the old log is kept.
CREATE TABLE public.test_audmis (id int, gone int, note text, touched int);
SELECT pgaudix.enable('public.test_audmis', 'audit', '{touched}');
INSERT INTO public.test_audmis VALUES (1, 42, 'first', 0);
INSERT INTO pgaudix.ddl_guard VALUES (pg_backend_pid());
DROP TABLE public.test_audmis;
CREATE TABLE public.test_audmis (id int, note text, touched int);
INSERT INTO public.test_audmis VALUES (1, 'first', 0);
DELETE FROM pgaudix.ddl_guard WHERE pid = pg_backend_pid();
BEGIN;
CREATE TRIGGER pgaudix_audit_trigger AFTER INSERT OR UPDATE OR DELETE ON public.test_audmis
    FOR EACH ROW EXECUTE FUNCTION pgaudix.audit_trigger('"audit"."test_audmis_audit"');
ALTER TABLE public.test_audmis ENABLE ALWAYS TRIGGER pgaudix_audit_trigger;
COMMIT;
BEGIN;
CREATE TRIGGER pgaudix_truncate_trigger AFTER TRUNCATE ON public.test_audmis
    FOR EACH STATEMENT EXECUTE FUNCTION pgaudix.truncate_trigger('audit', 'test_audmis_audit');
ALTER TABLE public.test_audmis ENABLE ALWAYS TRIGGER pgaudix_truncate_trigger;
COMMIT;
-- The table is not audited, and its audit table is as it was dumped
SELECT dml_trigger_exists, truncate_trigger_exists
FROM pgaudix.status() WHERE source_table = 'test_audmis';
SELECT audit_operation,
       to_jsonb(a) - ARRAY(SELECT unnest(pgaudix.reserved_columns())::text) AS mirrors
FROM audit.test_audmis_audit a ORDER BY audit_id;
-- Rebuilt with that call, the old log kept aside
SELECT pgaudix.disable('public.test_audmis');
ALTER TABLE audit.test_audmis_audit RENAME TO test_audmis_audit_old;
SELECT pgaudix.enable('public.test_audmis', 'audit', '{touched}');
SELECT audit_schema, audit_table, audit_schema_pinned, ignore_columns
FROM pgaudix.monitored_tables WHERE source_table = 'test_audmis';
INSERT INTO public.test_audmis VALUES (2, 'second', 0);
UPDATE public.test_audmis SET touched = 1 WHERE id = 2;   -- skipped
UPDATE public.test_audmis SET note = 'third' WHERE id = 2;
SELECT audit_operation, id, note, touched FROM audit.test_audmis_audit ORDER BY audit_id;
SELECT audit_operation,
       to_jsonb(a) - ARRAY(SELECT unnest(pgaudix.reserved_columns())::text) AS mirrors
FROM audit.test_audmis_audit_old a ORDER BY audit_id;
SELECT pgaudix.disable('public.test_audmis', drop_data := true);
DROP TABLE public.test_audmis, audit.test_audmis_audit_old;

-- ============================================================
-- Test 101: a dropped slot in an audit table in its own schema
-- ============================================================
-- Test 67 again: the DDL is refused, with the enable() call that puts the
-- rebuilt audit table back in schema audit.
CREATE TABLE public.test_audslot (id int, a int);
SELECT pgaudix.enable('public.test_audslot', 'audit');
INSERT INTO public.test_audslot VALUES (1, 10);
ALTER TABLE audit.test_audslot_audit ADD COLUMN junk int;
ALTER TABLE audit.test_audslot_audit DROP COLUMN junk;
DO $$
BEGIN
    ALTER TABLE public.test_audslot ADD COLUMN b int;
    RAISE NOTICE 'ERROR: the ALTER should have been refused (audit table out of alignment)';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END;
$$;
SELECT pgaudix.disable('public.test_audslot');
ALTER TABLE audit.test_audslot_audit RENAME TO test_audslot_audit_old;
SELECT pgaudix.enable('public.test_audslot', 'audit');
ALTER TABLE public.test_audslot ADD COLUMN b int;
INSERT INTO public.test_audslot VALUES (2, 20, 200);
SELECT audit_operation, id, a, b FROM audit.test_audslot_audit ORDER BY audit_id;
SELECT count(*) AS old_log_rows FROM audit.test_audslot_audit_old;
SELECT pgaudix.disable('public.test_audslot', drop_data := true);
DROP TABLE public.test_audslot, audit.test_audslot_audit_old;
DROP SCHEMA audit;

-- ============================================================
-- Test 102: the rebuild advice can be run as it is
-- ============================================================
-- The disable() and enable() calls of the advice, quoting included, give
-- back the registration as it was.
CREATE SCHEMA "Test Aud";
CREATE TABLE public."Test AudHint" (id int, "Touched At" int);
SELECT pgaudix.enable('public."Test AudHint"', 'Test Aud', '{"Touched At"}');
SELECT pgaudix.rebuild_hint('public', 'Test AudHint') AS hint;
DO $$
DECLARE
    v_hint text := pgaudix.rebuild_hint('public', 'Test AudHint');
BEGIN
    EXECUTE 'SELECT ' || substring(v_hint from '^run (pgaudix\.disable\(.*\)) \(the audit table is kept\)');
    ALTER TABLE "Test Aud"."Test AudHint_audit" RENAME TO "Test AudHint_audit_old";
    EXECUTE 'SELECT ' || substring(v_hint from 'then run (pgaudix\.enable\(.*\)) to rebuild it$');
END;
$$;
SELECT source_schema, source_table, audit_schema, audit_table, audit_schema_pinned, ignore_columns
FROM pgaudix.monitored_tables WHERE source_table = 'Test AudHint';
SELECT pgaudix.disable('public."Test AudHint"', drop_data := true);
DROP TABLE public."Test AudHint", "Test Aud"."Test AudHint_audit_old";
DROP SCHEMA "Test Aud";
-- An UPDATE filter without an audit schema of its own
CREATE TABLE public.test_audhint (id int, a int);
SELECT pgaudix.enable('public.test_audhint', NULL, '{a}');
SELECT pgaudix.rebuild_hint('public', 'test_audhint') AS hint;
SELECT pgaudix.disable('public.test_audhint', drop_data := true);
DROP TABLE public.test_audhint;

-- Re-create test_orders for final cleanup block
CREATE TABLE public.test_orders (
    id      serial PRIMARY KEY,
    amount  numeric(10,2),
    status  text
);
SELECT pgaudix.enable('public.test_orders');

-- ============================================================
-- Cleanup
-- ============================================================
SELECT pgaudix.disable('public.test_orders', drop_data := true);
DROP TABLE public.test_orders;
DROP EXTENSION pgaudix;
