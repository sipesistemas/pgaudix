-- pgaudix regression tests: virtual generated columns (PostgreSQL 18+ only)
-- Selected by the Makefile when pg_config reports version 18 or later.
CREATE EXTENSION pgaudix;

-- ============================================================
-- Virtual generated columns are mirrored but never written
-- ============================================================
-- A virtual column has no stored value, so the trigger never writes it: the
-- audit column stays NULL and the value can be derived from the audited
-- columns at any time. It is kept as a live column (not a dropped slot) so
-- the attnum alignment survives pg_dump/restore. Stored generated columns
-- are mirrored with their values.
CREATE TABLE public.test_virtual (
    id int,
    a  int,
    v  int GENERATED ALWAYS AS (a * 2) VIRTUAL,
    s  int GENERATED ALWAYS AS (a * 3) STORED
);
SELECT pgaudix.enable('public.test_virtual');

SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_virtual_audit'
  AND column_name NOT LIKE 'audit\_%'
ORDER BY ordinal_position;

INSERT INTO public.test_virtual (id, a) VALUES (1, 5);
UPDATE public.test_virtual SET a = 6;

-- A virtual column added later must keep the attnum alignment of the
-- columns that follow it
ALTER TABLE public.test_virtual
    ADD COLUMN w int GENERATED ALWAYS AS (a + 1) VIRTUAL,
    ADD COLUMN b text;
INSERT INTO public.test_virtual (id, a, b) VALUES (2, 7, 'x');
ALTER TABLE public.test_virtual RENAME COLUMN b TO b2;
ALTER TABLE public.test_virtual DROP COLUMN w;
ALTER TABLE public.test_virtual ADD COLUMN c int;
INSERT INTO public.test_virtual (id, a, b2, c) VALUES (3, 8, 'y', 9);

SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_virtual_audit'
  AND column_name NOT LIKE 'audit\_%'
ORDER BY ordinal_position;

SELECT audit_operation, id, a, v, s, b2, c
FROM public.test_virtual_audit
ORDER BY audit_id;

-- The virtual value is derivable from the audited data
SELECT id, a * 2 AS v
FROM public.test_virtual_audit
WHERE audit_operation = 'U';

SELECT pgaudix.disable('public.test_virtual', drop_data := true);
DROP TABLE public.test_virtual;

-- ============================================================
-- Virtual column slots survive a logical dump/restore
-- ============================================================
-- pg_dump does not recreate dropped columns. A placeholder that was dropped
-- to reserve the virtual column's attnum disappears on restore, and the audit
-- table must still line up with the source afterwards.
CREATE TABLE public.test_virt_restore (
    id int,
    v  int GENERATED ALWAYS AS (id * 2) VIRTUAL,
    s  text
);
SELECT pgaudix.enable('public.test_virt_restore');
INSERT INTO public.test_virt_restore (id, s) VALUES (1, 'one');

-- Simulate the restored audit table: same live columns, no dropped slots
CREATE TABLE public.test_virt_restore_audit_new (LIKE public.test_virt_restore_audit INCLUDING ALL);
INSERT INTO public.test_virt_restore_audit_new SELECT * FROM public.test_virt_restore_audit;
ALTER SEQUENCE public.test_virt_restore_audit_audit_id_seq OWNED BY public.test_virt_restore_audit_new.audit_id;
DROP TABLE public.test_virt_restore_audit;
ALTER TABLE public.test_virt_restore_audit_new RENAME TO test_virt_restore_audit;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.test_virt_restore_audit FROM PUBLIC;

ALTER TABLE public.test_virt_restore ADD COLUMN z int;
SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'test_virt_restore_audit'
  AND column_name NOT LIKE 'audit\_%'
ORDER BY ordinal_position;

INSERT INTO public.test_virt_restore (id, s, z) VALUES (2, 'two', 3);
SELECT audit_operation, id, s, z
FROM public.test_virt_restore_audit
ORDER BY id;

SELECT pgaudix.disable('public.test_virt_restore', drop_data := true);
DROP TABLE public.test_virt_restore;

-- ============================================================
-- A source column named like a gap placeholder does not break DDL sync
-- ============================================================
CREATE TABLE public.test_gap_name (id int, "_pgaudix_gap_3" int);
SELECT pgaudix.enable('public.test_gap_name');
ALTER TABLE public.test_gap_name ADD COLUMN v int GENERATED ALWAYS AS (id + 1) VIRTUAL;
ALTER TABLE public.test_gap_name ADD COLUMN c int;
INSERT INTO public.test_gap_name (id, "_pgaudix_gap_3", c) VALUES (1, 2, 3);
SELECT audit_operation, id, "_pgaudix_gap_3", c FROM public.test_gap_name_audit;
SELECT pgaudix.disable('public.test_gap_name', drop_data := true);
DROP TABLE public.test_gap_name;

-- ============================================================
-- ignore_columns: virtual generated columns are never compared (they hold
-- no stored value, and their audit column stays NULL); stored ones are
-- ============================================================
CREATE TABLE public.test_virt_ign (
    id int,
    a  int,
    vv int GENERATED ALWAYS AS (a * 10) VIRTUAL,
    sv int GENERATED ALWAYS AS (a * 100) STORED,
    b  int
);
SELECT pgaudix.enable('public.test_virt_ign', NULL, '{a, vv}');
INSERT INTO public.test_virt_ign (id, a, b) VALUES (1, 1, 1);
UPDATE public.test_virt_ign SET b = 1;   -- nothing changed: skipped
UPDATE public.test_virt_ign SET a = 2;   -- sv (stored, compared) changes: recorded
SELECT pgaudix.set_ignore_columns('public.test_virt_ign', '{a, sv}');
UPDATE public.test_virt_ign SET a = 3;   -- vv changes but is never compared: skipped
UPDATE public.test_virt_ign SET b = 2;   -- recorded
SELECT audit_operation, id, a, vv, sv, b FROM public.test_virt_ign_audit ORDER BY audit_id;
SELECT pgaudix.disable('public.test_virt_ign', drop_data := true);
DROP TABLE public.test_virt_ign;

DROP EXTENSION pgaudix;
