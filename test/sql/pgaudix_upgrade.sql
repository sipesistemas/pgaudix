-- pgaudix upgrade path: 1.0.0 -> 1.1.0 -> 1.2.0 -> 1.2.1 -> 1.2.2

CREATE EXTENSION pgaudix VERSION '1.0.0';

CREATE TABLE public.test_upg (id int PRIMARY KEY, name text);
SELECT pgaudix.enable('public.test_upg');
INSERT INTO public.test_upg VALUES (1, 'before');
-- The current library works with the 1.0.0 objects (no ignore_columns in the
-- registry yet): every UPDATE is recorded
UPDATE public.test_upg SET name = name;
SELECT audit_operation, id, name FROM public.test_upg_audit ORDER BY audit_id;

CREATE ROLE pgaudix_test_upg;
GRANT USAGE ON SCHEMA pgaudix TO pgaudix_test_upg;
GRANT EXECUTE ON FUNCTION pgaudix.enable(regclass) TO pgaudix_test_upg;

ALTER EXTENSION pgaudix UPDATE TO '1.1.0';
SELECT extversion FROM pg_extension WHERE extname = 'pgaudix';

-- Existing registrations keep following their source's schema
SELECT source_table, audit_schema, audit_table, audit_schema_pinned
FROM pgaudix.monitored_tables;
CREATE SCHEMA test_upg_src;
ALTER TABLE public.test_upg SET SCHEMA test_upg_src;
INSERT INTO test_upg_src.test_upg VALUES (2, 'after');
SELECT audit_operation, id, name FROM test_upg_src.test_upg_audit ORDER BY audit_id;

-- The GRANT on the 1.0.0 signature survives; the new one is not PUBLIC
SELECT has_function_privilege('pgaudix_test_upg', 'pgaudix.enable(regclass)', 'EXECUTE') AS one_arg,
       has_function_privilege('pgaudix_test_upg', 'pgaudix.enable(regclass, name)', 'EXECUTE') AS two_args;

-- The new signature works on an upgraded install
CREATE SCHEMA test_upg_aud;
CREATE TABLE public.test_upg2 (id int);
SELECT pgaudix.enable('public.test_upg2', audit_schema := 'test_upg_aud');
INSERT INTO public.test_upg2 VALUES (1);
SELECT audit_operation, id FROM test_upg_aud.test_upg2_audit;

GRANT EXECUTE ON FUNCTION pgaudix.enable(regclass, name) TO pgaudix_test_upg;

-- 1.1.0 -> 1.2.0
ALTER EXTENSION pgaudix UPDATE TO '1.2.0';
SELECT extversion FROM pg_extension WHERE extname = 'pgaudix';

-- Existing registrations keep recording every UPDATE
SELECT source_table, ignore_columns FROM pgaudix.monitored_tables ORDER BY id;
UPDATE test_upg_src.test_upg SET name = name WHERE id = 2;
SELECT audit_operation, id, name FROM test_upg_src.test_upg_audit ORDER BY audit_id;

-- The GRANTs on the older signatures survive; the new functions are not PUBLIC
SELECT has_function_privilege('pgaudix_test_upg', 'pgaudix.enable(regclass, name)', 'EXECUTE') AS two_args,
       has_function_privilege('pgaudix_test_upg', 'pgaudix.enable(regclass, name, name[])', 'EXECUTE') AS three_args,
       has_function_privilege('pgaudix_test_upg', 'pgaudix.set_ignore_columns(regclass, name[])', 'EXECUTE') AS set_ignore;

-- The filter works on an upgraded install, for old and new registrations
SELECT pgaudix.set_ignore_columns('test_upg_src.test_upg', '{name}');
UPDATE test_upg_src.test_upg SET name = 'ignored' WHERE id = 2;
SELECT count(*) AS u_rows FROM test_upg_src.test_upg_audit WHERE audit_operation = 'U';
CREATE TABLE public.test_upg3 (id int, v int);
SELECT pgaudix.enable('public.test_upg3', NULL, '{}');
INSERT INTO public.test_upg3 VALUES (1, 1);
UPDATE public.test_upg3 SET v = 1;
UPDATE public.test_upg3 SET v = 2;
SELECT audit_operation, id, v FROM public.test_upg3_audit ORDER BY audit_id;

-- Under 1.2.0 a column dropped by DROP DOMAIN ... CASCADE left its mirror
-- live (test 94 of pgaudix_test): a dump/restore would restore the audit
-- table out of alignment. The update to 1.2.1 drops it.
CREATE DOMAIN public.test_upg_dom AS int;
CREATE TABLE public.test_upg4 (id int, d public.test_upg_dom, note text);
SELECT pgaudix.enable('public.test_upg4');
INSERT INTO public.test_upg4 VALUES (1, 42, 'first');
DROP DOMAIN public.test_upg_dom CASCADE;
SELECT attname AS mirror FROM pg_attribute
WHERE attrelid = 'public.test_upg4_audit'::regclass AND attnum > 0 AND NOT attisdropped
  AND attname <> ALL (pgaudix.reserved_columns())
ORDER BY attnum;
-- The same with the audit table in a schema of its own
CREATE SCHEMA audit;
CREATE DOMAIN public.test_upg_dom5 AS int;
CREATE TABLE public.test_upg5 (id int, d public.test_upg_dom5, note text);
SELECT pgaudix.enable('public.test_upg5', 'audit');
INSERT INTO public.test_upg5 VALUES (1, 42, 'first');
DROP DOMAIN public.test_upg_dom5 CASCADE;
SELECT attname AS mirror FROM pg_attribute
WHERE attrelid = 'audit.test_upg5_audit'::regclass AND attnum > 0 AND NOT attisdropped
  AND attname <> ALL (pgaudix.reserved_columns())
ORDER BY attnum;

-- 1.2.0 -> 1.2.1
ALTER EXTENSION pgaudix UPDATE TO '1.2.1';
SELECT extversion FROM pg_extension WHERE extname = 'pgaudix';
SELECT attname AS mirror FROM pg_attribute
WHERE attrelid = 'public.test_upg4_audit'::regclass AND attnum > 0 AND NOT attisdropped
  AND attname <> ALL (pgaudix.reserved_columns())
ORDER BY attnum;
INSERT INTO public.test_upg4 VALUES (2, 'second');
SELECT audit_operation, id, note FROM public.test_upg4_audit ORDER BY audit_id;
SELECT attname AS mirror FROM pg_attribute
WHERE attrelid = 'audit.test_upg5_audit'::regclass AND attnum > 0 AND NOT attisdropped
  AND attname <> ALL (pgaudix.reserved_columns())
ORDER BY attnum;
INSERT INTO public.test_upg5 VALUES (2, 'second');
SELECT audit_operation, id, note FROM audit.test_upg5_audit ORDER BY audit_id;

-- 1.2.1 -> 1.2.2: the rebuild advice keeps the audit schema
ALTER EXTENSION pgaudix UPDATE TO '1.2.2';
SELECT extversion FROM pg_extension WHERE extname = 'pgaudix';
SELECT pgaudix.rebuild_hint('public', 'test_upg5') AS hint;

-- The upgraded catalog matches a fresh 1.2.2 install
REVOKE EXECUTE ON FUNCTION pgaudix.enable(regclass) FROM pgaudix_test_upg;
REVOKE EXECUTE ON FUNCTION pgaudix.enable(regclass, name) FROM pgaudix_test_upg;
CREATE TEMP TABLE upgraded AS
SELECT p.proname, pg_get_function_identity_arguments(p.oid) AS args,
       md5(pg_get_functiondef(p.oid)) AS def, p.proacl::text AS acl
FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'pgaudix' AND p.prokind = 'f';
CREATE TEMP TABLE upgraded_cols AS
SELECT attname, format_type(atttypid, atttypmod) AS type, attnotnull,
       pg_get_expr(d.adbin, d.adrelid) AS default_expr
FROM pg_attribute a
LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
WHERE a.attrelid = 'pgaudix.monitored_tables'::regclass AND a.attnum > 0 AND NOT a.attisdropped;
CREATE TEMP TABLE upgraded_evt AS
SELECT evtname, evtevent, evtenabled, evtfoid::regproc::text AS func, evttags::text AS tags
FROM pg_event_trigger;

SELECT pgaudix.disable('test_upg_src.test_upg', drop_data := true);
SELECT pgaudix.disable('public.test_upg2', drop_data := true);
SELECT pgaudix.disable('public.test_upg3', drop_data := true);
SELECT pgaudix.disable('public.test_upg4', drop_data := true);
SELECT pgaudix.disable('public.test_upg5', drop_data := true);
DROP TABLE test_upg_src.test_upg, public.test_upg2, public.test_upg3, public.test_upg4,
           public.test_upg5;
DROP SCHEMA test_upg_src, test_upg_aud, audit;
REVOKE ALL ON SCHEMA pgaudix FROM pgaudix_test_upg;
DROP EXTENSION pgaudix;
DROP ROLE pgaudix_test_upg;

CREATE EXTENSION pgaudix;
SELECT extversion FROM pg_extension WHERE extname = 'pgaudix';

SELECT coalesce(u.proname, f.proname) AS proname, coalesce(u.args, f.args) AS args,
       u.def IS NOT NULL AS in_upgraded, f.def IS NOT NULL AS in_fresh,
       u.def = f.def AS same_definition, u.acl IS NOT DISTINCT FROM f.acl AS same_acl
FROM upgraded u
FULL JOIN (
    SELECT p.proname, pg_get_function_identity_arguments(p.oid) AS args,
           md5(pg_get_functiondef(p.oid)) AS def, p.proacl::text AS acl
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'pgaudix' AND p.prokind = 'f'
) f USING (proname, args)
WHERE u.def IS DISTINCT FROM f.def OR u.acl IS DISTINCT FROM f.acl;

SELECT * FROM upgraded_cols
EXCEPT
SELECT attname, format_type(atttypid, atttypmod), attnotnull, pg_get_expr(d.adbin, d.adrelid)
FROM pg_attribute a
LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
WHERE a.attrelid = 'pgaudix.monitored_tables'::regclass AND a.attnum > 0 AND NOT a.attisdropped;

-- Event triggers (tags, state, function) match too
(SELECT * FROM upgraded_evt
 EXCEPT
 SELECT evtname, evtevent, evtenabled, evtfoid::regproc::text, evttags::text FROM pg_event_trigger)
UNION ALL
(SELECT evtname, evtevent, evtenabled, evtfoid::regproc::text, evttags::text FROM pg_event_trigger
 EXCEPT
 SELECT * FROM upgraded_evt);

DROP EXTENSION pgaudix;
