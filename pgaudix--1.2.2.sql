-- pgaudix: automatic table auditing with column mirroring and DDL sync
-- Version 1.2.2
--
-- This is the full install script for a fresh `CREATE EXTENSION pgaudix`.
-- It must always reflect the COMPLETE schema of version 1.2.2.

\echo Use "CREATE EXTENSION pgaudix" to load this file. \quit

-- ============================================================
-- Configuration tables
-- ============================================================

CREATE TABLE pgaudix.monitored_tables (
    id              serial PRIMARY KEY,
    source_oid      oid UNIQUE,     -- NULL: source not found after a restore (orphan)
    source_schema   name NOT NULL,
    source_table    name NOT NULL,
    audit_schema    name NOT NULL,
    audit_table     name NOT NULL,
    audit_oid       oid,
    created_at      timestamptz NOT NULL DEFAULT now(),
    -- false: the audit table follows the source's schema (SET SCHEMA moves it
    -- too). true: enable() was given an audit schema, and the audit table
    -- stays there whatever happens to the source's schema.
    audit_schema_pinned boolean NOT NULL DEFAULT false,
    -- UPDATE filter (set_ignore_columns()). NULL: every UPDATE is recorded.
    -- Otherwise an UPDATE is recorded only if a column not listed here
    -- changed; '{}' skips only UPDATEs that change nothing. Columns are kept
    -- by name (in source attnum order) and follow RENAME / DROP COLUMN.
    ignore_columns  name[],
    UNIQUE (source_schema, source_table)
);

-- Dump the registry contents with pg_dump (extension member tables are skipped
-- otherwise). OIDs change on a logical restore; heal_registry() re-resolves them.
SELECT pg_catalog.pg_extension_config_dump('pgaudix.monitored_tables', '');
SELECT pg_catalog.pg_extension_config_dump('pgaudix.monitored_tables_id_seq', '');

-- DDL-sync recursion guard. ddl_sync() and enable() run ALTER TABLE on audit
-- tables, which fires ddl_sync() again; while a backend has a row here the
-- nested invocation returns immediately. A table (owned by the extension
-- owner, no PUBLIC access) is used instead of a custom GUC because any role
-- can SET a custom GUC and silently disable the sync. Rows are always deleted
-- before the statement ends, and a rollback removes them on error.
-- TRUNCATE bookkeeping: while a TRUNCATE of a monitored partitioned root is
-- running, its per-leaf triggers fire too. The root's trigger records how many
-- leaf triggers will follow so they do not each write a duplicate T row. A
-- table (not a GUC) so it cannot be set by users to hide a TRUNCATE.
CREATE TABLE pgaudix.truncate_pending (
    pid          integer NOT NULL,
    audit_key    text    NOT NULL,   -- schema.table of the audit table
    writer_relid oid     NOT NULL,   -- partitioned relation that wrote the T row
    xid          bigint  NOT NULL,   -- txid_current() of the TRUNCATE
    audit_id     bigint  NOT NULL,   -- the T row it wrote
    remaining    integer NOT NULL,   -- descendants' triggers still to fire
    PRIMARY KEY (pid, audit_key, writer_relid)
);

CREATE TABLE pgaudix.ddl_guard (
    pid integer PRIMARY KEY
);

-- ============================================================
-- heal_registry(): re-resolve stale OIDs after pg_dump/restore
-- ============================================================
-- source_oid / audit_oid are the authoritative keys at runtime, but they are
-- invalid after a logical dump/restore. For every row whose OID no longer
-- exists, look the table up again by (schema, name). The source is only
-- re-bound if it is the source of that row (is_source_of(): it carries the
-- pgaudix DML trigger naming the row's audit table), so an unrelated table
-- that reused the name of a dropped source, or a monitored table renamed
-- onto the name of a stale registration, is never captured.

-- ============================================================
-- reserved_columns(): the audit metadata column names
-- ============================================================
-- Single source of truth for the names a source column may not use. The
-- last one (audit_app_user_ip) defines the attnum offset used by ddl_sync().
CREATE FUNCTION pgaudix.reserved_columns()
RETURNS name[]
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $func$
    SELECT ARRAY['audit_id', 'audit_operation', 'audit_timestamp', 'audit_txid',
                 'audit_user', 'audit_client_addr', 'audit_app_name',
                 'audit_app_user', 'audit_app_user_ip']::pg_catalog.name[]
$func$;

-- ============================================================
-- audit_name(): the audit table name for a source table name
-- ============================================================
-- Shared by enable() and the RENAME handling of ddl_sync(): a `name` value
-- is silently truncated at 63 bytes, so a source name that leaves no room
-- for the suffix is rejected instead. Counts BYTES so multibyte names are
-- handled correctly.
CREATE FUNCTION pgaudix.audit_name(p_table name)
RETURNS name
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $func$
BEGIN
    IF octet_length(p_table::text) + octet_length('_audit') > 63 THEN
        RAISE EXCEPTION 'pgaudix: source table name % is too long (audit table name would exceed 63 bytes)',
            p_table;
    END IF;
    RETURN (p_table::text || '_audit')::pg_catalog.name;
END;
$func$;

-- ============================================================
-- audit_tgarg(): the DML trigger argument for an audit table
-- ============================================================
-- The C trigger receives the audit table as one force-quoted
-- "schema"."table" argument and validates that format. Built here for
-- enable(), the RENAME handling of ddl_sync() and is_source_of().
CREATE FUNCTION pgaudix.audit_tgarg(p_schema name, p_table name)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $func$
    SELECT '"' || replace(p_schema::text, '"', '""')
        || '"."' || replace(p_table::text, '"', '""') || '"'
$func$;

-- ============================================================
-- is_source_of(): does this relation feed this audit table?
-- ============================================================
-- The DML trigger pins a source relation to its audit table: its argument
-- names the audit table. That is the one fact that identifies the source of
-- a registration, whatever happened to OIDs (restore, reuse) or names
-- (RENAME, SET SCHEMA in progress): a relation is the source of a registry
-- row if and only if it carries pgaudix_audit_trigger naming that row's
-- audit table. A trigger merely named like ours (another registration's,
-- or a clone inherited from a monitored partitioned root) does not count.
CREATE FUNCTION pgaudix.is_source_of(p_rel oid, p_audit_schema name, p_audit_table name)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $func$
    SELECT EXISTS (
        SELECT 1 FROM pg_catalog.pg_trigger t
        WHERE t.tgrelid = p_rel
          AND t.tgname = 'pgaudix_audit_trigger'
          AND NOT t.tgisinternal
          AND t.tgparentid = 0
          AND t.tgargs = pg_catalog.convert_to(pgaudix.audit_tgarg(p_audit_schema, p_audit_table),
                                               pg_catalog.getdatabaseencoding())
                         || pg_catalog.decode('00', 'hex')
    )
$func$;

-- ============================================================
-- rebuild_hint(): how to rebuild an audit table out of alignment
-- ============================================================
-- disable() first: while registered, an audit table renamed by hand gets
-- its registered name back. The enable() call registers the table again
-- as it is registered now: in its audit schema when enable() was given
-- one, with its UPDATE filter. Given only the table, enable() would put
-- the new audit table next to the source and record every UPDATE.
CREATE FUNCTION pgaudix.rebuild_hint(p_schema name, p_table name)
RETURNS text
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $func$
    SELECT pg_catalog.format(
        'run pgaudix.disable(%1$s) (the audit table is kept), rename the audit table to keep its history, then run pgaudix.enable(%2$s) to rebuild it',
        t.target,
        pg_catalog.concat_ws(', ', t.target,
            CASE WHEN mt.audit_schema_pinned OR mt.ignore_columns IS NOT NULL
                 THEN pg_catalog.quote_nullable(
                          CASE WHEN mt.audit_schema_pinned THEN mt.audit_schema::text END)
            END,
            pg_catalog.quote_literal(mt.ignore_columns::text)))
    FROM (SELECT pg_catalog.quote_literal(pg_catalog.format('%I.%I', p_schema, p_table)) AS target) t
    LEFT JOIN pgaudix.monitored_tables mt
      ON mt.source_schema = p_schema AND mt.source_table = p_table
$func$;

-- ============================================================
-- check_alignment(): refuse an audit table restored out of alignment
-- ============================================================
-- A dump taken with pgaudix older than 1.2.1 after DROP DOMAIN / COLLATION /
-- FUNCTION ... CASCADE dropped a column of the source (and before any other
-- DDL on it) holds that column's mirror, which drop_cleanup() did not drop.
-- Restored, the mirrors of the columns after it sit one attnum higher than
-- their columns, the last one past the source's last attnum. Synced by
-- attnum, ddl_sync() dropped that last mirror and renamed the dropped
-- column's mirror onto its name: the history of one column lost, another's
-- shown under its name. Such an audit table can only be rebuilt. A restore
-- creates the triggers after the tables and their data, and
-- trigger_check() refuses the DML trigger: the table is left unaudited,
-- and its audit table out of reach of ddl_sync() and drop_cleanup(), until
-- it is rebuilt. With the trigger in place its DDL could not be refused
-- for long: once a column is added, renamed or dropped (DROP ... CASCADE
-- too), nothing shows the audit table out of alignment any more, and the
-- next DDL is synced by attnum. ddl_sync() checks too, for a trigger that
-- got there some other way. A live table never has a mirror past the
-- source's last attnum (attnums are not recycled), and one left there by a
-- last column dropped that way, with no column of its name in the source,
-- is dropped by ddl_sync() as usual.
CREATE FUNCTION pgaudix.check_alignment(p_source oid, p_audit oid)
RETURNS void
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $func$
DECLARE
    v_offset     integer;
    v_misaligned record;
    v_source     record;
    v_audit      record;
BEGIN
    SELECT a.attnum INTO v_offset
    FROM pg_catalog.pg_attribute a
    WHERE a.attrelid = p_audit
      AND a.attname = 'audit_app_user_ip'
      AND NOT a.attisdropped;

    -- A live mirror on another column's slot...
    SELECT aud.attname, aud.attnum - v_offset AS slot, a.attnum
    INTO v_misaligned
    FROM pg_catalog.pg_attribute aud
    JOIN pg_catalog.pg_attribute a
      ON a.attrelid = p_source
     AND a.attname = aud.attname
     AND a.attnum > 0
     AND NOT a.attisdropped
    WHERE aud.attrelid = p_audit
      AND aud.attnum > v_offset
      AND NOT aud.attisdropped
      AND aud.attnum - v_offset <> a.attnum
    ORDER BY aud.attnum
    LIMIT 1;

    -- ...and one past the source's last attnum
    IF NOT FOUND OR NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_attribute aud
        WHERE aud.attrelid = p_audit
          AND NOT aud.attisdropped
          AND aud.attnum - v_offset > (
              SELECT coalesce(max(s.attnum), 0) FROM pg_catalog.pg_attribute s
              WHERE s.attrelid = p_source AND s.attnum > 0)
    ) THEN
        RETURN;
    END IF;

    SELECT n.nspname, c.relname INTO v_source
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE c.oid = p_source;

    SELECT n.nspname, c.relname INTO v_audit
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE c.oid = p_audit;

    RAISE EXCEPTION 'pgaudix: audit table % is out of alignment with %.%: column % is mirrored at attnum % instead of % (restored from a dump taken with pgaudix older than 1.2.1 after DROP ... CASCADE dropped a column of the table); %',
        pg_catalog.format('%I.%I', v_audit.nspname, v_audit.relname),
        v_source.nspname, v_source.relname,
        v_misaligned.attname, v_misaligned.slot, v_misaligned.attnum,
        pgaudix.rebuild_hint(v_source.nspname, v_source.relname);
END;
$func$;

CREATE FUNCTION pgaudix.heal_registry()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pgaudix, pg_catalog, pg_temp
AS $func$
DECLARE
    mon         record;
    v_src_oid   oid;
    v_audit_oid oid;
    v_ids       integer[];
    v_srcs      oid[];
    v_audits    oid[];
    v_locked    boolean := false;
    i           integer;
BEGIN
    -- Two passes at most: the first, without a lock, finds out whether any
    -- row needs healing (only after a restore, in practice); the second runs
    -- under the lock taken below.
    LOOP
        v_ids    := '{}';
        v_srcs   := '{}';
        v_audits := '{}';

        -- A stored OID is stale when it no longer exists OR when it now
        -- belongs to a relation with a different name: after a restore the old
        -- OID may have been reused by an unrelated table, and trusting it
        -- would make ddl_sync() and disable() act on that table.
        FOR mon IN
            SELECT mt.*
            FROM pgaudix.monitored_tables mt
            WHERE NOT EXISTS (
                      SELECT 1 FROM pg_catalog.pg_class c
                      JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid
                      WHERE c.oid = mt.source_oid
                        AND n.nspname = mt.source_schema AND c.relname = mt.source_table)
               OR mt.audit_oid IS NULL
               OR NOT EXISTS (
                      SELECT 1 FROM pg_catalog.pg_class c
                      JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid
                      WHERE c.oid = mt.audit_oid
                        AND n.nspname = mt.audit_schema AND c.relname = mt.audit_table)
            ORDER BY mt.id
        LOOP
            SELECT c.oid INTO v_src_oid
            FROM pg_catalog.pg_class c
            JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid
            WHERE n.nspname = mon.source_schema AND c.relname = mon.source_table
              AND pgaudix.is_source_of(c.oid, mon.audit_schema, mon.audit_table);

            -- Name not found: keep the stored OID only while it is still this
            -- source (a RENAME / ALTER SCHEMA in progress, before ddl_sync()
            -- updates the registered names): its trigger names this row's
            -- audit table. An OID reused by an unrelated relation, or by
            -- another monitored table, becomes NULL: the row is an orphan
            -- until disable() removes it.
            IF v_src_oid IS NULL
               AND pgaudix.is_source_of(mon.source_oid, mon.audit_schema, mon.audit_table) THEN
                v_src_oid := mon.source_oid;
            END IF;

            SELECT c.oid INTO v_audit_oid
            FROM pg_catalog.pg_class c
            JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid
            WHERE n.nspname = mon.audit_schema AND c.relname = mon.audit_table;

            -- Same rule for the audit table: keep the stored OID while it is
            -- an audit table (last metadata column present) that no other row
            -- registered under its current name. Every audit table looks
            -- alike, so without the second condition an OID reused by another
            -- monitored table's audit table would capture that table's log.
            IF v_audit_oid IS NULL AND EXISTS (
                SELECT 1 FROM pg_catalog.pg_attribute a
                WHERE a.attrelid = mon.audit_oid
                  AND a.attname = 'audit_app_user_ip' AND NOT a.attisdropped
            ) AND NOT EXISTS (
                SELECT 1 FROM pgaudix.monitored_tables o
                JOIN pg_catalog.pg_class c ON c.oid = mon.audit_oid
                JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid
                WHERE o.id <> mon.id
                  AND o.audit_schema = n.nspname AND o.audit_table = c.relname
            ) THEN
                v_audit_oid := mon.audit_oid;
            END IF;

            IF v_src_oid IS DISTINCT FROM mon.source_oid
               OR v_audit_oid IS DISTINCT FROM mon.audit_oid THEN
                v_ids    := array_append(v_ids, mon.id);
                v_srcs   := array_append(v_srcs, v_src_oid);
                v_audits := array_append(v_audits, v_audit_oid);
            END IF;
        END LOOP;

        EXIT WHEN cardinality(v_ids) = 0 OR v_locked;

        -- One healer at a time. After a restore every DDL statement on a
        -- monitored table heals, and pg_restore -j runs them in parallel:
        -- each healer took its rows from its own snapshot, so concurrent
        -- healers updated overlapping sets of rows in different orders (and
        -- ddl_sync() then locks its own row FOR UPDATE) and deadlocked; the
        -- statement that lost failed, leaving a table without its audit
        -- trigger or its primary key. SHARE ROW EXCLUSIVE conflicts with
        -- itself and with every write to the registry, and is held until
        -- commit: once granted, the healers before this one have committed,
        -- and the rows are read again (a new snapshot per statement in READ
        -- COMMITTED) without the ones they healed. Taken only when there is
        -- something to heal, so it does not serialize DDL otherwise.
        LOCK TABLE pgaudix.monitored_tables IN SHARE ROW EXCLUSIVE MODE;
        v_locked := true;
    END LOOP;

    -- Nothing to heal: no write, so no lock on the registry either
    IF cardinality(v_ids) = 0 THEN
        RETURN;
    END IF;

    -- Release the OIDs of every row to update before assigning the new ones:
    -- after a restore two rows can hold each other's OID, and the UNIQUE on
    -- source_oid is checked row by row.
    UPDATE pgaudix.monitored_tables SET source_oid = NULL WHERE id = ANY (v_ids);

    FOR i IN 1 .. coalesce(array_length(v_ids, 1), 0) LOOP
        UPDATE pgaudix.monitored_tables
        SET source_oid = v_srcs[i], audit_oid = v_audits[i]
        WHERE id = v_ids[i];
    END LOOP;
END;
$func$;

-- ============================================================
-- C trigger function declaration
-- ============================================================

CREATE FUNCTION pgaudix.audit_trigger()
    RETURNS trigger
    AS 'pgaudix', 'pgaudix_trigger'
    LANGUAGE c
    SECURITY DEFINER
    SET search_path = pgaudix, pg_catalog, pg_temp;

-- Each backend caches, per source table, the audit INSERT plan and the
-- UPDATE filter read from the registry. This sends a relcache invalidation of
-- the source (delivered to every backend at commit) so they are rebuilt.
CREATE FUNCTION pgaudix.invalidate_plan_cache(target_table regclass)
    RETURNS void
    AS 'pgaudix', 'pgaudix_invalidate_plan_cache'
    LANGUAGE c
    STRICT
    SET search_path = pgaudix, pg_catalog, pg_temp;

-- The attnum of a live column of a relation, or NULL. Read through the
-- syscache: with a lock held on the relation it reflects the latest
-- committed catalog, while a query on pg_attribute in a REPEATABLE READ
-- transaction would still see the columns of its snapshot.
CREATE FUNCTION pgaudix.column_attnum(target_table regclass, column_name name)
    RETURNS smallint
    AS 'pgaudix', 'pgaudix_column_attnum'
    LANGUAGE c
    STABLE
    STRICT
    SET search_path = pgaudix, pg_catalog, pg_temp;

-- ============================================================
-- ignore_columns_of(): validate and normalize an ignore_columns list
-- ============================================================
-- NULL stays NULL (filter off). Otherwise every element must name a column
-- of the table; the result has no duplicates and follows the column order.
-- The caller must hold a lock on the table (see column_attnum()).
CREATE FUNCTION pgaudix.ignore_columns_of(target_table regclass, ignore_columns name[])
RETURNS name[]
LANGUAGE plpgsql
STABLE
SET search_path = pgaudix, pg_catalog, pg_temp
AS $func$
DECLARE
    v_col     name;
    v_attnum  smallint;
    v_attnums smallint[] := '{}';
    v_names   name[] := '{}';
BEGIN
    IF ignore_columns IS NULL THEN
        RETURN NULL;
    END IF;

    IF array_ndims(ignore_columns) > 1 THEN
        RAISE EXCEPTION 'pgaudix: ignore_columns must be a one-dimensional array'
            USING ERRCODE = 'array_subscript_error';
    END IF;

    IF array_position(ignore_columns, NULL) IS NOT NULL THEN
        RAISE EXCEPTION 'pgaudix: ignore_columns cannot contain NULL'
            USING ERRCODE = 'null_value_not_allowed';
    END IF;

    FOREACH v_col IN ARRAY ignore_columns LOOP
        v_attnum := pgaudix.column_attnum(target_table, v_col);
        -- NULL: no such live column; <= 0: a system column (ctid, ...)
        IF v_attnum IS NULL OR v_attnum <= 0 THEN
            RAISE EXCEPTION 'pgaudix: column "%" of relation % does not exist', v_col, target_table
                USING ERRCODE = 'undefined_column';
        END IF;
        v_attnums := v_attnums || v_attnum;
        v_names   := v_names || v_col;
    END LOOP;

    RETURN ARRAY(
        SELECT DISTINCT ON (u.attnum) u.attname
        FROM unnest(v_attnums, v_names) AS u(attnum, attname)
        ORDER BY u.attnum
    );
END;
$func$;

-- ============================================================
-- PL/pgSQL TRUNCATE trigger function (M1)
-- ============================================================

CREATE FUNCTION pgaudix.truncate_trigger()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pgaudix, pg_catalog, pg_temp
AS $func$
DECLARE
    v_key       text := TG_ARGV[0] || '.' || TG_ARGV[1];
    v_relkind   "char";
    v_remaining integer;
    v_writer    oid;
    v_total     integer;
    v_fired     integer := 0;
    v_keep      bigint;
    v_audit_id  bigint;
    rec         record;
    -- Besides ENABLE ALWAYS ('A'), a trigger fires when its state matches the
    -- session's replication role: 'O' under origin/local, 'R' under replica.
    -- A descendant whose trigger will not fire must not be waited for.
    v_fires     "char" := CASE WHEN current_setting('session_replication_role') = 'replica'
                               THEN 'R' ELSE 'O' END;
BEGIN
    -- One TRUNCATE statement fires this trigger on every relation it
    -- truncates: the partitioned root, intermediate partitioned tables and
    -- every leaf (each carries its own copy so that a direct TRUNCATE of a
    -- partition is audited). Partitioned relations use a BEFORE trigger and
    -- leaves an AFTER trigger; PostgreSQL fires all BEFORE statement triggers
    -- of a TRUNCATE before any AFTER one, in the order of the statement's
    -- relation list. A partitioned relation records the T row and how many
    -- of its descendants' triggers will follow in this statement; those find
    -- the record of an ancestor and stay quiet. If a descendant was listed
    -- before its ancestor, the ancestor absorbs the descendant's record.

    -- Quiet if an ancestor recorded this statement already
    UPDATE pgaudix.truncate_pending p
    SET remaining = p.remaining - 1
    WHERE p.pid = pg_backend_pid() AND p.audit_key = v_key
      AND p.xid = txid_current() AND p.remaining > 0
      AND p.writer_relid IN (
          WITH RECURSIVE up(relid) AS (
              SELECT i.inhparent FROM pg_catalog.pg_inherits i WHERE i.inhrelid = TG_RELID
              UNION
              SELECT i.inhparent FROM pg_catalog.pg_inherits i JOIN up ON i.inhrelid = up.relid
          )
          SELECT relid FROM up
      )
    RETURNING p.remaining, p.writer_relid INTO v_remaining, v_writer;

    IF FOUND THEN
        IF v_remaining = 0 THEN
            DELETE FROM pgaudix.truncate_pending
            WHERE pid = pg_backend_pid() AND audit_key = v_key AND writer_relid = v_writer;
        END IF;
        RETURN NULL;
    END IF;

    SELECT c.relkind INTO v_relkind FROM pg_catalog.pg_class c WHERE c.oid = TG_RELID;

    IF v_relkind <> 'p' THEN
        EXECUTE format('INSERT INTO %I.%I (audit_operation) VALUES (''T'')',
                       TG_ARGV[0], TG_ARGV[1]);
        RETURN NULL;
    END IF;

    -- Descendants whose trigger will fire in this statement (a leaf whose
    -- trigger is disabled, or enabled for the other replication role, is
    -- left out: it would never consume its share of the count)
    SELECT count(*) INTO v_total
    FROM pg_catalog.pg_partition_tree(TG_RELID) pt
    JOIN pg_catalog.pg_trigger t ON t.tgrelid = pt.relid
    WHERE pt.relid <> TG_RELID
      AND t.tgname = 'pgaudix_truncate_trigger'
      AND NOT t.tgisinternal
      AND t.tgenabled IN ('A', v_fires);

    -- Absorb the records of descendants that were listed before this
    -- relation in the same statement: keep one T row, drop the others, and
    -- count the triggers of their subtrees that already fired
    FOR rec IN
        SELECT p.writer_relid, p.audit_id, p.remaining,
               (SELECT count(*)
                FROM pg_catalog.pg_partition_tree(p.writer_relid) pt
                JOIN pg_catalog.pg_trigger t ON t.tgrelid = pt.relid
                WHERE pt.relid <> p.writer_relid
                  AND t.tgname = 'pgaudix_truncate_trigger'
                  AND NOT t.tgisinternal
                  AND t.tgenabled IN ('A', v_fires)) AS total
        FROM pgaudix.truncate_pending p
        WHERE p.pid = pg_backend_pid() AND p.audit_key = v_key
          AND p.xid = txid_current()
          AND p.writer_relid IN (
              SELECT pt.relid FROM pg_catalog.pg_partition_tree(TG_RELID) pt
              WHERE pt.relid <> TG_RELID)
        ORDER BY p.audit_id
    LOOP
        v_fired := v_fired + (rec.total - rec.remaining) + 1;
        IF v_keep IS NULL THEN
            v_keep := rec.audit_id;
        ELSE
            EXECUTE format('DELETE FROM %I.%I WHERE audit_id = $1',
                           TG_ARGV[0], TG_ARGV[1]) USING rec.audit_id;
        END IF;
        DELETE FROM pgaudix.truncate_pending
        WHERE pid = pg_backend_pid() AND audit_key = v_key
          AND writer_relid = rec.writer_relid;
    END LOOP;

    IF v_keep IS NULL THEN
        EXECUTE format('INSERT INTO %I.%I (audit_operation) VALUES (''T'') RETURNING audit_id',
                       TG_ARGV[0], TG_ARGV[1]) INTO v_audit_id;
    ELSE
        v_audit_id := v_keep;
    END IF;

    -- A record of ours left by an earlier statement of this transaction
    -- (a descendant trigger that did not fire) is superseded
    DELETE FROM pgaudix.truncate_pending
    WHERE pid = pg_backend_pid() AND audit_key = v_key AND writer_relid = TG_RELID;

    IF v_total - v_fired > 0 THEN
        INSERT INTO pgaudix.truncate_pending
            (pid, audit_key, writer_relid, xid, audit_id, remaining)
        VALUES (pg_backend_pid(), v_key, TG_RELID, txid_current(), v_audit_id,
                v_total - v_fired);
    END IF;

    RETURN NULL;
END;
$func$;

-- ============================================================
-- audit_type(): the type an audit column uses for a source column
-- ============================================================
-- Domains carry NOT NULL / CHECK constraints with the type name, and audit
-- rows for TRUNCATE (and dropped history) hold NULLs, so a mirrored column
-- uses the domain's base type instead (resolved through nested domains,
-- keeping the base typmod, e.g. numeric(8,2)).

CREATE FUNCTION pgaudix.audit_type(p_typid oid, p_typmod integer)
RETURNS text
LANGUAGE sql
STABLE
SET search_path = pgaudix, pg_catalog, pg_temp
AS $func$
    -- Walk a domain (or a domain over a domain) down to its base type. An
    -- array whose element type is a domain is rebuilt as an array of the
    -- element's base type, so domain constraints never bind audit columns.
    WITH RECURSIVE walk(typid, typmod, depth) AS (
        SELECT p_typid, p_typmod, 0
        UNION ALL
        SELECT t.typbasetype, t.typtypmod, w.depth + 1
        FROM walk w
        JOIN pg_catalog.pg_type t ON t.oid = w.typid
        WHERE t.typtype = 'd' AND w.depth < 32
    ),
    base AS (
        SELECT w.typid, w.typmod FROM walk w ORDER BY w.depth DESC LIMIT 1
    ),
    elem AS (
        WITH RECURSIVE ewalk(typid, typmod, depth) AS (
            SELECT t.typelem, b.typmod, 0
            FROM base b
            JOIN pg_catalog.pg_type t ON t.oid = b.typid
            WHERE t.typelem <> 0
              AND t.typsubscript = 'pg_catalog.array_subscript_handler'::regproc
            UNION ALL
            SELECT t.typbasetype, t.typtypmod, e.depth + 1
            FROM ewalk e
            JOIN pg_catalog.pg_type t ON t.oid = e.typid
            WHERE t.typtype = 'd' AND e.depth < 32
        )
        SELECT e.typid, e.typmod, e.depth FROM ewalk e ORDER BY e.depth DESC LIMIT 1
    )
    SELECT CASE
               WHEN e.depth > 0 AND eb.typarray <> 0
                   THEN format_type(eb.typarray, e.typmod)
               ELSE format_type(b.typid, b.typmod)
           END
    FROM base b
    LEFT JOIN elem e ON true
    LEFT JOIN pg_catalog.pg_type eb ON eb.oid = e.typid;
$func$;

-- ============================================================
-- Caller identification and ownership check
-- ============================================================
-- Inside a SECURITY DEFINER function current_user is already the function
-- owner, but the "role" GUC still reflects the caller's SET ROLE, so the
-- effective invoking role is that GUC when set, else session_user.

CREATE FUNCTION pgaudix.invoker()
RETURNS name
LANGUAGE sql
STABLE
SET search_path = pgaudix, pg_catalog, pg_temp
AS $func$
    SELECT CASE
        WHEN current_setting('role', true) IS NULL
          OR current_setting('role', true) IN ('', 'none')
        THEN session_user
        ELSE current_setting('role', true)::name
    END;
$func$;

-- enable()/disable() run as the extension owner (superuser), so they must
-- check by themselves that the caller is allowed to manage the target table:
-- a superuser, or the table owner (directly or through role membership).
CREATE FUNCTION pgaudix.check_table_owner(target_table regclass)
RETURNS void
LANGUAGE plpgsql
STABLE
SET search_path = pgaudix, pg_catalog, pg_temp
AS $func$
DECLARE
    v_invoker name := pgaudix.invoker();
    v_owner   oid;
BEGIN
    SELECT c.relowner INTO v_owner
    FROM pg_catalog.pg_class c
    WHERE c.oid = target_table;

    IF v_owner IS NULL THEN
        RAISE EXCEPTION 'pgaudix: relation % does not exist', target_table::oid;
    END IF;

    IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.rolname = v_invoker AND r.rolsuper)
       OR pg_catalog.pg_has_role(v_invoker, v_owner, 'USAGE') THEN
        RETURN;
    END IF;

    RAISE EXCEPTION 'pgaudix: must be owner of table % to manage its auditing', target_table
        USING ERRCODE = 'insufficient_privilege';
END;
$func$;

-- ============================================================
-- sync_partition_triggers(): reconcile per-leaf TRUNCATE triggers
-- ============================================================
-- A statement-level TRUNCATE trigger on a partitioned root does not fire when
-- a partition is truncated directly, so every leaf of a monitored partitioned
-- root carries its own pgaudix_truncate_trigger. Leaves come and go (ATTACH,
-- DETACH) and the audit table can be renamed, so instead of tracking them
-- one by one this function makes the catalog match the registry:
--   * every current leaf gets the trigger with the current audit name;
--   * any pgaudix_truncate_trigger on a table that is neither a monitored
--     source nor a leaf of a monitored partitioned root is dropped.

CREATE FUNCTION pgaudix.sync_partition_triggers()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pgaudix, pg_catalog, pg_temp
AS $func$
DECLARE
    rec       record;
    v_tgargs  bytea;
BEGIN
    -- Ensure every member of every monitored partition tree (leaves and
    -- intermediate partitioned tables) has the trigger: BEFORE on partitioned
    -- relations, AFTER on leaves (see truncate_trigger())
    FOR rec IN
        SELECT pt.relid AS leaf, mt.audit_schema, mt.audit_table,
               CASE WHEN c.relkind = 'p' THEN 'BEFORE' ELSE 'AFTER' END AS timing,
               -- tgtype: TRIGGER_TYPE_TRUNCATE (32) [| TRIGGER_TYPE_BEFORE (2)]
               CASE WHEN c.relkind = 'p' THEN 34 ELSE 32 END AS tgtype
        FROM pgaudix.monitored_tables mt
        JOIN pg_catalog.pg_class root ON root.oid = mt.source_oid AND root.relkind = 'p'
        CROSS JOIN LATERAL pg_catalog.pg_partition_tree(mt.source_oid) pt
        JOIN pg_catalog.pg_class c ON c.oid = pt.relid
        WHERE pt.relid <> mt.source_oid AND c.relkind IN ('r', 'p')
        ORDER BY pt.relid
    LOOP
        -- pg_trigger.tgargs stores each argument as a NUL-terminated string
        v_tgargs := convert_to(rec.audit_schema::text, getdatabaseencoding()) || '\x00'::bytea
                 || convert_to(rec.audit_table::text,  getdatabaseencoding()) || '\x00'::bytea;

        CONTINUE WHEN EXISTS (
            SELECT 1 FROM pg_catalog.pg_trigger t
            WHERE t.tgrelid = rec.leaf
              AND t.tgname = 'pgaudix_truncate_trigger'
              AND NOT t.tgisinternal
              AND t.tgenabled = 'A'
              AND t.tgtype = rec.tgtype
              AND t.tgargs = v_tgargs
        );

        IF EXISTS (
            SELECT 1 FROM pg_catalog.pg_trigger t
            WHERE t.tgrelid = rec.leaf
              AND t.tgname = 'pgaudix_truncate_trigger'
              AND NOT t.tgisinternal
        ) THEN
            EXECUTE format(
                'DROP TRIGGER pgaudix_truncate_trigger ON %s',
                rec.leaf::regclass
            );
        END IF;
        EXECUTE format(
            'CREATE TRIGGER pgaudix_truncate_trigger '
            '%s TRUNCATE ON %s '
            'FOR EACH STATEMENT EXECUTE FUNCTION pgaudix.truncate_trigger(%L, %L)',
            rec.timing, rec.leaf::regclass, rec.audit_schema, rec.audit_table
        );
        EXECUTE format(
            'ALTER TABLE %s ENABLE ALWAYS TRIGGER pgaudix_truncate_trigger',
            rec.leaf::regclass
        );
    END LOOP;

    -- Drop the trigger from tables that no longer belong to a monitored tree
    FOR rec IN
        SELECT t.tgrelid
        FROM pg_catalog.pg_trigger t
        WHERE t.tgname = 'pgaudix_truncate_trigger'
          AND NOT t.tgisinternal
          AND NOT EXISTS (
              SELECT 1 FROM pgaudix.monitored_tables mt
              WHERE mt.source_oid = t.tgrelid
          )
          AND NOT EXISTS (
              SELECT 1
              FROM pgaudix.monitored_tables mt
              JOIN pg_catalog.pg_class root ON root.oid = mt.source_oid AND root.relkind = 'p'
              CROSS JOIN LATERAL pg_catalog.pg_partition_tree(mt.source_oid) pt
              WHERE pt.relid = t.tgrelid
          )
        ORDER BY t.tgrelid
    LOOP
        EXECUTE format(
            'DROP TRIGGER IF EXISTS pgaudix_truncate_trigger ON %s',
            rec.tgrelid::regclass
        );
    END LOOP;
END;
$func$;

-- ============================================================
-- enable(target_table regclass, audit_schema name, ignore_columns name[])
-- ============================================================
-- audit_schema NULL: the audit table is created in the source's schema and
-- follows it. Otherwise it is created in that schema and stays there
-- (monitored_tables.audit_schema_pinned).
-- ignore_columns: the UPDATE filter (see set_ignore_columns()); NULL records
-- every UPDATE.

CREATE FUNCTION pgaudix.enable(target_table regclass, audit_schema name, ignore_columns name[])
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pgaudix, pg_catalog, pg_temp
AS $func$
DECLARE
    v_pinned    boolean := enable.audit_schema IS NOT NULL;
    v_audit_schema name := enable.audit_schema;
    v_invoker   name;
    v_schema    name;
    v_table     name;
    v_audit     name;
    v_audit_fqn text;
    v_audit_tgarg text;
    v_cols      text := '';
    v_relkind   "char";
    v_relpersist "char";
    v_relispart boolean;
    v_inherit   text;
    v_max_attnum int;
    v_audit_oid oid;
    v_gap       name;
    v_gap_cols  name[] := '{}';
    v_ignore    name[];
    rec         record;
BEGIN
    -- The caller must own the table (or be a superuser)
    PERFORM pgaudix.check_table_owner(target_table);

    -- Serialize concurrent enable() calls (H3)
    LOCK TABLE pgaudix.monitored_tables IN EXCLUSIVE MODE;

    -- Re-bind registry rows whose OIDs went stale (pg_dump/restore)
    PERFORM pgaudix.heal_registry();

    -- Resolve schema, table name, relkind, persistence and partition status
    SELECT n.nspname, c.relname, c.relkind, c.relpersistence, c.relispartition
    INTO v_schema, v_table, v_relkind, v_relpersist, v_relispart
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid
    WHERE c.oid = target_table;

    -- Partitioned tables and table inheritance are not supported: a
    -- pg_dump/pg_restore of an audited partition tree can lose rows, and one
    -- of an audited inheritance child can leave it unaudited. ddl_sync()
    -- keeps an audited table from joining either later.
    IF v_relkind = 'p' THEN
        RAISE EXCEPTION 'pgaudix: cannot audit %.%: partitioned tables are not supported',
            v_schema, v_table
            USING ERRCODE = 'feature_not_supported';
    END IF;
    IF v_relispart THEN
        RAISE EXCEPTION 'pgaudix: cannot audit %.%: it is a partition of %; partitioned tables are not supported',
            v_schema, v_table,
            (SELECT i.inhparent::regclass FROM pg_catalog.pg_inherits i WHERE i.inhrelid = target_table)
            USING ERRCODE = 'feature_not_supported';
    END IF;

    -- Reject views, materialized views, foreign tables, indexes, sequences, etc. (A5)
    -- Only ordinary tables ('r') are supported.
    IF v_relkind <> 'r' THEN
        RAISE EXCEPTION 'pgaudix: %.% is not a regular table (relkind=%)',
            v_schema, v_table, v_relkind;
    END IF;

    SELECT string_agg(i.inhparent::regclass::text, ', ' ORDER BY i.inhseqno)
    INTO v_inherit
    FROM pg_catalog.pg_inherits i
    WHERE i.inhrelid = target_table;
    IF v_inherit IS NOT NULL THEN
        RAISE EXCEPTION 'pgaudix: cannot audit %.%: it inherits from %; table inheritance (INHERITS) is not supported',
            v_schema, v_table, v_inherit
            USING ERRCODE = 'feature_not_supported';
    END IF;

    SELECT string_agg(i.inhrelid::regclass::text, ', ' ORDER BY i.inhrelid::regclass::text)
    INTO v_inherit
    FROM pg_catalog.pg_inherits i
    WHERE i.inhparent = target_table;
    IF v_inherit IS NOT NULL THEN
        RAISE EXCEPTION 'pgaudix: cannot audit %.%: inherited by %; table inheritance (INHERITS) is not supported',
            v_schema, v_table, v_inherit
            USING ERRCODE = 'feature_not_supported';
    END IF;

    -- Reject system catalogs to avoid catastrophic side effects
    IF v_schema IN ('pg_catalog', 'information_schema') OR v_schema LIKE 'pg\_%' ESCAPE '\' THEN
        RAISE EXCEPTION 'pgaudix: cannot audit system table %.%', v_schema, v_table;
    END IF;

    -- Reject the extension's own tables (registry, guard): auditing them would
    -- write audit rows on every enable()/disable() and on every DDL statement
    IF v_schema = 'pgaudix' THEN
        RAISE EXCEPTION 'pgaudix: cannot audit %.%: tables of the pgaudix schema belong to the extension',
            v_schema, v_table;
    END IF;

    IF NOT v_pinned THEN
        v_audit_schema := v_schema;
    ELSE
        IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_namespace n WHERE n.nspname = v_audit_schema) THEN
            RAISE EXCEPTION 'pgaudix: audit schema % does not exist', v_audit_schema
                USING ERRCODE = 'invalid_schema_name';
        END IF;
        IF v_audit_schema IN ('pg_catalog', 'information_schema', 'pgaudix')
           OR v_audit_schema LIKE 'pg\_%' ESCAPE '\' THEN
            RAISE EXCEPTION 'pgaudix: % cannot hold audit tables', v_audit_schema;
        END IF;
        -- enable() creates the audit table as the extension owner, so the
        -- schema's own CREATE privilege would never be checked: a table owner
        -- could drop its log into any schema of the database.
        v_invoker := pgaudix.invoker();
        IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.rolname = v_invoker AND r.rolsuper)
           AND NOT pg_catalog.has_schema_privilege(v_invoker, v_audit_schema, 'CREATE') THEN
            RAISE EXCEPTION 'pgaudix: must have CREATE on schema % to put audit tables there', v_audit_schema
                USING ERRCODE = 'insufficient_privilege';
        END IF;
    END IF;

    -- Reject names that would silently truncate past NAMEDATALEN (63 bytes)
    v_audit := pgaudix.audit_name(v_table);

    -- Validate the UPDATE filter. The lock keeps a concurrent DROP / RENAME
    -- COLUMN from invalidating the list until the registration is written;
    -- it is taken after the registry lock above, the order every enable()
    -- uses, so two of them (or an enable() and a DDL) cannot deadlock on it.
    IF enable.ignore_columns IS NOT NULL THEN
        EXECUTE format('LOCK TABLE ONLY %s IN ACCESS SHARE MODE', target_table);
    END IF;
    v_ignore := pgaudix.ignore_columns_of(target_table, enable.ignore_columns);

    -- Reject source columns that collide with reserved audit metadata names (bug #7)
    IF EXISTS (
        SELECT 1 FROM pg_catalog.pg_attribute a
        WHERE a.attrelid = target_table AND a.attnum > 0 AND NOT a.attisdropped
          AND a.attname = ANY (pgaudix.reserved_columns())
    ) THEN
        RAISE EXCEPTION 'pgaudix: cannot audit %.%: a source column name collides with a reserved audit metadata column (%)',
            v_schema, v_table, array_to_string(pgaudix.reserved_columns(), ', ');
    END IF;

    -- Reject tables whose attnum span would overflow the audit table column
    -- limit. The audit table reserves one slot per source attnum (gap fillers
    -- included) plus the fixed metadata columns (bug #9).
    SELECT max(att.attnum) INTO v_max_attnum
    FROM pg_catalog.pg_attribute att
    WHERE att.attrelid = target_table AND att.attnum > 0;
    IF v_max_attnum IS NOT NULL AND (9 + v_max_attnum) > 1600 THEN
        RAISE EXCEPTION 'pgaudix: cannot audit %.%: audit table would need % columns (9 metadata + % attnum span), exceeding the 1600-column limit',
            v_schema, v_table, 9 + v_max_attnum, v_max_attnum;
    END IF;

    v_audit_fqn := format('%I.%I', v_audit_schema, v_audit);

    -- Force-quoted form for C trigger argument validation (C2)
    v_audit_tgarg := pgaudix.audit_tgarg(v_audit_schema, v_audit);

    -- Check not already monitored
    IF EXISTS (
        SELECT 1 FROM pgaudix.monitored_tables
        WHERE source_oid = target_table
    ) THEN
        RAISE EXCEPTION 'pgaudix: table %.% is already monitored',
            v_schema, v_table;
    END IF;

    -- A row registered under this name whose source could not be found
    -- (restore that left the table out) is an orphan; its audit table may
    -- still hold history, so it is not silently replaced
    IF EXISTS (
        SELECT 1 FROM pgaudix.monitored_tables
        WHERE (source_schema, source_table) = (v_schema, v_table)
    ) THEN
        RAISE EXCEPTION 'pgaudix: a stale registration of %.% exists (its source table was not found); run pgaudix.disable(%) first',
            v_schema, v_table, quote_literal(format('%I.%I', v_schema, v_table));
    END IF;

    -- Check audit table does not already exist
    IF EXISTS (
        SELECT 1 FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid
        WHERE n.nspname = v_audit_schema AND c.relname = v_audit
    ) THEN
        RAISE EXCEPTION 'pgaudix: audit table % already exists', v_audit_fqn;
    END IF;

    -- Build column definitions from source table (with gap fillers for attnum alignment)
    FOR rec IN
        SELECT gs.n AS src_attnum, a.attname,
               pgaudix.audit_type(a.atttypid, a.atttypmod) AS type_name
        FROM generate_series(
            1,
            (SELECT max(att.attnum) FROM pg_catalog.pg_attribute att
             WHERE att.attrelid = target_table AND att.attnum > 0)
        ) gs(n)
        LEFT JOIN pg_catalog.pg_attribute a
          ON a.attrelid = target_table AND a.attnum = gs.n
         AND a.attnum > 0 AND NOT a.attisdropped
         -- Virtual generated columns (PG18+) have no stored value, so the C
         -- trigger never writes them: they are mirrored as always-NULL columns.
         -- A live column (not a dropped slot) keeps the attnum alignment
         -- across pg_dump/restore, which does not recreate dropped columns.
        ORDER BY gs.n
    LOOP
        IF rec.attname IS NOT NULL THEN
            v_cols := v_cols || format(', %I %s', rec.attname, rec.type_name);
        ELSE
            -- Gap filler: pick a name that no source column uses, and remember
            -- it so only the fillers we created are dropped below (never a real
            -- mirrored column that happens to look like one).
            v_gap := '_pgaudix_gap_' || rec.src_attnum;
            WHILE EXISTS (
                SELECT 1 FROM pg_catalog.pg_attribute a
                WHERE a.attrelid = target_table AND a.attname = v_gap
                  AND a.attnum > 0 AND NOT a.attisdropped
            ) LOOP
                v_gap := v_gap || '_';
            END LOOP;
            v_gap_cols := v_gap_cols || v_gap;
            v_cols := v_cols || format(', %I int', v_gap);
        END IF;
    END LOOP;

    -- Hold the DDL-sync recursion guard for the rest of enable(): the CREATE
    -- TABLE of the audit table, the ALTERs on it and the ALTER TABLE ...
    -- ENABLE ALWAYS on the source would otherwise fire ddl_sync before the
    -- table is registered.
    INSERT INTO pgaudix.ddl_guard (pid) VALUES (pg_backend_pid())
    ON CONFLICT (pid) DO NOTHING;

    -- Create the audit table. Mirror the source table's persistence so an
    -- UNLOGGED source is not audited by a durable (permanent) table (bug #10).
    EXECUTE format(
        'CREATE %s TABLE %s ('
        '    audit_id            bigserial PRIMARY KEY,'
        '    audit_operation     char(1) NOT NULL CHECK (audit_operation IN (''I'',''U'',''D'',''T'')),'
        '    audit_timestamp     timestamptz NOT NULL DEFAULT clock_timestamp(),'
        '    audit_txid          bigint NOT NULL DEFAULT txid_current(),'
        '    audit_user          name NOT NULL DEFAULT session_user,'
        '    audit_client_addr   inet DEFAULT inet_client_addr(),'
        '    audit_app_name      text DEFAULT current_setting(''application_name''),'
        '    audit_app_user      text DEFAULT nullif(current_setting(''pgaudix.app_user'', true), ''''),'
        '    audit_app_user_ip   text DEFAULT nullif(current_setting(''pgaudix.app_user_ip'', true), '''')'
        '    %s'
        ')',
        CASE WHEN v_relpersist = 'u' THEN 'UNLOGGED' ELSE '' END,
        v_audit_fqn, v_cols
    );

    -- Drop exactly the gap fillers created above to leave matching attnum holes
    FOREACH v_gap IN ARRAY v_gap_cols LOOP
        EXECUTE format('ALTER TABLE %s DROP COLUMN %I', v_audit_fqn, v_gap);
    END LOOP;

    -- Create index on audit_timestamp
    EXECUTE format(
        'CREATE INDEX ON %s (audit_timestamp)', v_audit_fqn
    );

    -- Restrict direct modification of audit table (M2, A6)
    EXECUTE format(
        'REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON %s FROM PUBLIC',
        v_audit_fqn
    );

    -- Capture the audit table OID for robust, name-independent DDL tracking (bug #2)
    SELECT c.oid INTO v_audit_oid
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid
    WHERE n.nspname = v_audit_schema AND c.relname = v_audit;

    -- Create the DML audit trigger on the source table. ENABLE ALWAYS so auditing
    -- keeps working under session_replication_role = 'replica' (bug #4).
    EXECUTE format(
        'CREATE TRIGGER pgaudix_audit_trigger '
        'AFTER INSERT OR UPDATE OR DELETE ON %I.%I '
        'FOR EACH ROW EXECUTE FUNCTION pgaudix.audit_trigger(%L)',
        v_schema, v_table, v_audit_tgarg
    );
    EXECUTE format(
        'ALTER TABLE %I.%I ENABLE ALWAYS TRIGGER pgaudix_audit_trigger',
        v_schema, v_table
    );

    -- Create the TRUNCATE audit trigger (M1), also ENABLE ALWAYS (bug #4).
    -- BEFORE on a partitioned table, AFTER on a plain one (see truncate_trigger())
    EXECUTE format(
        'CREATE TRIGGER pgaudix_truncate_trigger '
        '%s TRUNCATE ON %I.%I '
        'FOR EACH STATEMENT EXECUTE FUNCTION pgaudix.truncate_trigger(%L, %L)',
        CASE WHEN v_relkind = 'p' THEN 'BEFORE' ELSE 'AFTER' END,
        v_schema, v_table, v_audit_schema, v_audit
    );
    EXECUTE format(
        'ALTER TABLE %I.%I ENABLE ALWAYS TRIGGER pgaudix_truncate_trigger',
        v_schema, v_table
    );

    -- Register in monitored_tables (with source + audit OID for H2 / bug #2)
    INSERT INTO pgaudix.monitored_tables
        (source_oid, source_schema, source_table, audit_schema, audit_table, audit_oid,
         audit_schema_pinned, ignore_columns)
    VALUES (target_table, v_schema, v_table, v_audit_schema, v_audit, v_audit_oid, v_pinned,
            v_ignore);

    -- For a partitioned table, the statement-level TRUNCATE trigger on the root
    -- does NOT fire when an individual partition is truncated directly, so each
    -- leaf gets its own trigger (bug #5). Leaves attached or detached later are
    -- reconciled by ddl_sync through the same function.
    PERFORM pgaudix.sync_partition_triggers();

    DELETE FROM pgaudix.ddl_guard WHERE pid = pg_backend_pid();
END;
$func$;

-- The 1.1.0 signature, kept so existing GRANTs on it keep working
CREATE FUNCTION pgaudix.enable(target_table regclass, audit_schema name)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = pgaudix, pg_catalog, pg_temp
AS $func$
    SELECT pgaudix.enable(target_table, audit_schema, NULL::pg_catalog.name[]);
$func$;

-- The 1.0.0 signature, kept so existing GRANTs on it keep working
CREATE FUNCTION pgaudix.enable(target_table regclass)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = pgaudix, pg_catalog, pg_temp
AS $func$
    SELECT pgaudix.enable(target_table, NULL::pg_catalog.name, NULL::pg_catalog.name[]);
$func$;

-- ============================================================
-- set_ignore_columns(target_table regclass, ignore_columns name[])
-- ============================================================
-- Change the UPDATE filter of a monitored table without disable()/enable():
--   NULL         every UPDATE is recorded (the default);
--   '{}'         UPDATEs that change no column are not recorded;
--   '{a, b}'     UPDATEs that change only a and/or b are not recorded.
-- Columns are compared byte for byte (IS DISTINCT FROM semantics for NULL).
-- Takes effect in this session at once, and in every other session once the
-- transaction commits (from its next transaction at the latest).

CREATE FUNCTION pgaudix.set_ignore_columns(target_table regclass, ignore_columns name[])
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pgaudix, pg_catalog, pg_temp
AS $func$
DECLARE
    v_ignore name[];
    mon      pgaudix.monitored_tables%ROWTYPE;
BEGIN
    -- The LOCK below names the table: a NULL, or an OID with no relation,
    -- would reach it as a syntax error. Fail as enable() and disable() do.
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_class c WHERE c.oid = target_table) THEN
        RAISE EXCEPTION 'pgaudix: relation % does not exist', target_table::oid;
    END IF;

    -- Keep a concurrent DROP / RENAME COLUMN (and its ddl_sync() update of
    -- the list) or ALTER ... OWNER from interleaving with the checks and the
    -- update below. Same order as ddl_sync(): the source, then the registry.
    EXECUTE format('LOCK TABLE ONLY %s IN ACCESS SHARE MODE', target_table);

    -- The caller must own the table (or be a superuser)
    PERFORM pgaudix.check_table_owner(target_table);

    -- Re-bind registry rows whose OIDs went stale (pg_dump/restore)
    PERFORM pgaudix.heal_registry();

    SELECT * INTO mon
    FROM pgaudix.monitored_tables mt
    WHERE mt.source_oid = target_table
    FOR UPDATE;

    IF NOT FOUND OR NOT pgaudix.is_source_of(target_table, mon.audit_schema, mon.audit_table) THEN
        RAISE EXCEPTION 'pgaudix: table % is not monitored', target_table;
    END IF;

    v_ignore := pgaudix.ignore_columns_of(target_table, set_ignore_columns.ignore_columns);

    UPDATE pgaudix.monitored_tables SET ignore_columns = v_ignore WHERE id = mon.id;

    PERFORM pgaudix.invalidate_plan_cache(target_table);
END;
$func$;

-- ============================================================
-- disable(target_table regclass, drop_data boolean)
-- ============================================================

CREATE FUNCTION pgaudix.disable(
    target_table regclass,
    drop_data boolean DEFAULT false
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pgaudix, pg_catalog, pg_temp
AS $func$
DECLARE
    v_schema    name;
    v_table     name;
    v_relkind   "char";
    rec         record;
    mon         pgaudix.monitored_tables%ROWTYPE;
BEGIN
    -- The caller must own the table (or be a superuser)
    PERFORM pgaudix.check_table_owner(target_table);

    -- Re-bind registry rows whose OIDs went stale (pg_dump/restore)
    PERFORM pgaudix.heal_registry();

    -- Resolve schema, table name and relkind
    SELECT n.nspname, c.relname, c.relkind
    INTO v_schema, v_table, v_relkind
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid
    WHERE c.oid = target_table;

    -- Find the registration by OID (H2); an orphan row (source not found
    -- by heal_registry(), source_oid NULL) is found by the registered name so
    -- it can be cleaned up
    SELECT * INTO mon
    FROM pgaudix.monitored_tables
    WHERE source_oid = target_table;
    IF NOT FOUND THEN
        SELECT * INTO mon
        FROM pgaudix.monitored_tables
        WHERE source_oid IS NULL
          AND (source_schema, source_table) = (v_schema, v_table);
    END IF;

    -- The row must describe this table: same registered name, or at least
    -- this table feeds the row's audit table. A stale OID reused by an
    -- unrelated table after a restore (not healed because the real source
    -- lost its trigger) matches neither, and dropping the audit table for it
    -- would destroy another table's log.
    IF FOUND AND (mon.source_schema, mon.source_table) IS DISTINCT FROM (v_schema, v_table)
       AND NOT pgaudix.is_source_of(target_table, mon.audit_schema, mon.audit_table) THEN
        mon := NULL;
    END IF;

    IF mon.id IS NULL THEN
        RAISE EXCEPTION 'pgaudix: table %.% is not monitored',
            v_schema, v_table;
    END IF;

    -- Drop the triggers (an orphan row never had them on this table)
    IF mon.source_oid = target_table THEN
        EXECUTE format(
            'DROP TRIGGER IF EXISTS pgaudix_audit_trigger ON %I.%I',
            v_schema, v_table
        );
        EXECUTE format(
            'DROP TRIGGER IF EXISTS pgaudix_truncate_trigger ON %I.%I',
            v_schema, v_table
        );
    END IF;

    -- Optionally drop the audit table
    IF drop_data THEN
        EXECUTE format(
            'DROP TABLE IF EXISTS %I.%I',
            mon.audit_schema, mon.audit_table
        );
    END IF;

    -- Remove registration
    DELETE FROM pgaudix.monitored_tables WHERE id = mon.id;

    -- Drop the per-leaf TRUNCATE triggers that belonged to this root, if any:
    -- once deregistered they are orphans and the reconciliation removes them
    PERFORM pgaudix.sync_partition_triggers();
END;
$func$;

-- ============================================================
-- status()
-- ============================================================

CREATE FUNCTION pgaudix.status()
RETURNS TABLE (
    source_schema           name,
    source_table            name,
    audit_schema            name,
    audit_table             name,
    created_at              timestamptz,
    audit_table_exists       boolean,
    dml_trigger_exists       boolean,
    dml_trigger_enabled      boolean,
    truncate_trigger_exists  boolean,
    truncate_trigger_enabled boolean
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pgaudix, pg_catalog, pg_temp
AS $func$
    -- Read-only on purpose: status() must work on a hot standby and inside a
    -- read-only transaction. Stale OIDs (pg_dump/restore) are resolved by
    -- name here; the registry itself is healed by enable()/disable()/DDL.
    WITH reg AS (
        SELECT mt.*,
               COALESCE(
                   (SELECT c.oid FROM pg_catalog.pg_class c
                    JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid
                    WHERE c.oid = mt.source_oid
                      AND n.nspname = mt.source_schema AND c.relname = mt.source_table),
                   (SELECT c.oid FROM pg_catalog.pg_class c
                    JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid
                    WHERE n.nspname = mt.source_schema AND c.relname = mt.source_table)
               ) AS src
        FROM pgaudix.monitored_tables mt
    )
    SELECT
        reg.source_schema, reg.source_table, reg.audit_schema, reg.audit_table,
        reg.created_at,
        EXISTS (
            SELECT 1 FROM pg_catalog.pg_class c
            JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid
            WHERE n.nspname = reg.audit_schema AND c.relname = reg.audit_table
        ) AS audit_table_exists,
        EXISTS (
            SELECT 1 FROM pg_catalog.pg_trigger t
            WHERE t.tgrelid = reg.src
              AND t.tgname = 'pgaudix_audit_trigger'
              AND NOT t.tgisinternal
        ) AS dml_trigger_exists,
        -- enabled = present AND not DISABLEd (tgenabled <> 'D'); a healthy audit
        -- trigger is 'A' (ENABLE ALWAYS) so it also fires under replica role (bug #4)
        EXISTS (
            SELECT 1 FROM pg_catalog.pg_trigger t
            WHERE t.tgrelid = reg.src
              AND t.tgname = 'pgaudix_audit_trigger'
              AND NOT t.tgisinternal
              AND t.tgenabled <> 'D'
        ) AS dml_trigger_enabled,
        EXISTS (
            SELECT 1 FROM pg_catalog.pg_trigger t
            WHERE t.tgrelid = reg.src
              AND t.tgname = 'pgaudix_truncate_trigger'
              AND NOT t.tgisinternal
        ) AS truncate_trigger_exists,
        EXISTS (
            SELECT 1 FROM pg_catalog.pg_trigger t
            WHERE t.tgrelid = reg.src
              AND t.tgname = 'pgaudix_truncate_trigger'
              AND NOT t.tgisinternal
              AND t.tgenabled <> 'D'
        ) AS truncate_trigger_enabled
    FROM reg
    ORDER BY reg.source_schema, reg.source_table;
$func$;

-- ============================================================
-- DDL event trigger: sync audit table on ALTER TABLE
-- ============================================================

CREATE FUNCTION pgaudix.ddl_sync()
RETURNS event_trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pgaudix, pg_catalog, pg_temp
AS $func$
DECLARE
    cmd         record;
    mon         record;
    cur         record;
    v_audit_fqn text;
    v_source_oid oid;
    v_audit_oid  oid;
    v_offset     int;
    v_new_schema name;
    v_new_table  name;
    v_new_audit  name;
    v_new_tgarg  text;
    v_new_audit_schema name;
    v_cur_audit_schema name;
    v_cur_audit_name   name;
    v_altered_tables   oid[];   -- tables named by ALTER TABLE, plus descendants
    v_affected_tables  oid[];   -- those, plus every table of a schema named by ALTER SCHEMA
    v_created_tables   oid[];   -- tables named by CREATE TABLE (new partitions)
    v_dropped_cols     name[];  -- mirrored columns dropped by this command
    v_renamed_from     name[];  -- mirrored columns renamed by this command ...
    v_renamed_to       name[];  -- ... and their new names
    v_ignore           name[];
    v_new_ignore       name[];
    v_rebuild          text;    -- how to rebuild an audit table out of alignment
BEGIN
    -- Guard against recursive invocations from our own ALTERs on audit tables
    -- (see pgaudix.ddl_guard). The row MUST be removed before returning (bug #1)
    -- so later DDL in the same transaction is synced normally.
    IF EXISTS (SELECT 1 FROM pgaudix.ddl_guard WHERE pid = pg_backend_pid()) THEN
        RETURN;
    END IF;

    -- One pass over the command list. pg_event_trigger_ddl_commands()
    -- reports only the table named in an ALTER TABLE: column changes
    -- propagate to inheritance children and partitions, so every altered
    -- table is expanded to all its descendants. ALTER SCHEMA (rename) moves
    -- every table of the schema at once. CREATE TABLE ... PARTITION OF adds
    -- a leaf to a tree; it only matters for the per-leaf TRUNCATE trigger
    -- reconciliation below.
    -- ALTER TYPE ... CASCADE on a composite type changes the columns of the
    -- typed tables built on it (CREATE TABLE ... OF type) without an ALTER
    -- TABLE event: those tables count as altered.
    -- ALTER VIEW / FOREIGN TABLE / MATERIALIZED VIEW ... RENAME COLUMN and
    -- ALTER INDEX / SEQUENCE ... RENAME also work on a plain table, under
    -- their own tags: they count as ALTER TABLE (normalized below).
    WITH RECURSIVE cmds AS (
        SELECT CASE WHEN dc.object_type IN ('table', 'table column')
                     AND dc.command_tag IN ('ALTER VIEW', 'ALTER FOREIGN TABLE',
                                            'ALTER MATERIALIZED VIEW', 'ALTER INDEX',
                                            'ALTER SEQUENCE')
                    THEN 'ALTER TABLE' ELSE dc.command_tag END AS command_tag,
               dc.object_type, dc.objid
        FROM pg_event_trigger_ddl_commands() dc
        WHERE (dc.command_tag IN ('ALTER TABLE', 'ALTER VIEW', 'ALTER FOREIGN TABLE',
                                  'ALTER MATERIALIZED VIEW', 'ALTER INDEX', 'ALTER SEQUENCE')
               AND dc.object_type IN ('table', 'table column'))
           OR dc.command_tag = 'ALTER SCHEMA'
           OR (dc.command_tag = 'CREATE TABLE' AND dc.object_type = 'table')
           OR (dc.command_tag = 'ALTER TYPE'
               AND dc.object_type IN ('composite type', 'composite type column'))
    ),
    altered(relid) AS (
        SELECT objid FROM cmds WHERE command_tag = 'ALTER TABLE'
        UNION
        SELECT typed.oid
        FROM cmds
        JOIN pg_catalog.pg_class comp ON comp.oid = cmds.objid
        JOIN pg_catalog.pg_class typed ON typed.reloftype = comp.reltype
        WHERE cmds.command_tag = 'ALTER TYPE'
        UNION
        SELECT i.inhrelid
        FROM pg_catalog.pg_inherits i
        JOIN altered a ON i.inhparent = a.relid
    ),
    in_schema(relid) AS (
        SELECT c.oid
        FROM cmds
        JOIN pg_catalog.pg_class c ON c.relnamespace = cmds.objid
        WHERE cmds.command_tag = 'ALTER SCHEMA'
          AND c.relkind IN ('r', 'p')
    )
    SELECT (SELECT coalesce(array_agg(relid), '{}') FROM altered),
           (SELECT coalesce(array_agg(relid), '{}') FROM in_schema)
               || (SELECT coalesce(array_agg(relid), '{}') FROM altered),
           (SELECT coalesce(array_agg(objid), '{}') FROM cmds WHERE command_tag = 'CREATE TABLE')
    INTO v_altered_tables, v_affected_tables, v_created_tables;

    -- Nothing to do unless the command touched a monitored table, an audit
    -- table, or a relation under a monitored partitioned root. Matched by
    -- OID and by name (after a restore the registered OIDs are stale). This
    -- keeps every unrelated CREATE TABLE / ALTER TABLE in the database (temp
    -- tables included) free of registry writes and the guard row.
    IF NOT EXISTS (
        WITH RECURSIVE up(relid) AS (
            SELECT relid FROM unnest(v_affected_tables || v_created_tables) AS t(relid)
            UNION
            SELECT i.inhparent
            FROM pg_catalog.pg_inherits i
            JOIN up ON i.inhrelid = up.relid
        ),
        named AS (
            SELECT up.relid, n.nspname, c.relname
            FROM up
            JOIN pg_catalog.pg_class c ON c.oid = up.relid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        )
        SELECT 1
        FROM pgaudix.monitored_tables mt
        JOIN named ON named.relid IN (mt.source_oid, mt.audit_oid)
                   OR (named.nspname, named.relname) IN ((mt.source_schema, mt.source_table),
                                                         (mt.audit_schema, mt.audit_table))
    ) THEN
        RETURN;
    END IF;

    INSERT INTO pgaudix.ddl_guard (pid) VALUES (pg_backend_pid());

    -- Re-bind registry rows whose OIDs went stale (pg_dump/restore)
    PERFORM pgaudix.heal_registry();

    -- Partitioned tables and table inheritance are not supported (see
    -- enable()): refuse a command that made an audited table a partition,
    -- an inheritance child or an inheritance parent (ATTACH PARTITION,
    -- INHERIT, CREATE TABLE ... INHERITS). The command's tables, their
    -- descendants and their ancestors cover every way in.
    FOR cur IN
        SELECT mt.source_schema, mt.source_table
        FROM pgaudix.monitored_tables mt
        WHERE mt.source_oid IN (
                  WITH RECURSIVE up(relid) AS (
                      SELECT relid FROM unnest(v_affected_tables || v_created_tables) AS t(relid)
                      UNION
                      SELECT i.inhparent
                      FROM pg_catalog.pg_inherits i
                      JOIN up ON i.inhrelid = up.relid
                  )
                  SELECT relid FROM up
              )
          AND EXISTS (
                  SELECT 1 FROM pg_catalog.pg_inherits i
                  WHERE i.inhrelid = mt.source_oid OR i.inhparent = mt.source_oid
              )
        ORDER BY mt.id
    LOOP
        RAISE EXCEPTION 'pgaudix: %.% is audited and cannot be part of a partition tree or an inheritance hierarchy (not supported); run pgaudix.disable(%) first',
            cur.source_schema, cur.source_table,
            quote_literal(format('%I.%I', cur.source_schema, cur.source_table))
            USING ERRCODE = 'feature_not_supported';
    END LOOP;

    -- ----------------------------------------------------------------
    -- Pre-pass: sync source_schema / source_table / audit_schema /
    -- audit_table for the monitored entries touched by this command
    -- whose current pg_class name no longer matches the registration.
    -- Covers RENAME TABLE, SET SCHEMA and ALTER SCHEMA RENAME (A2, H2),
    -- of the source and of its audit table (a pinned audit schema is
    -- renamed apart from the source's). Only the affected tables are
    -- examined: a registry row that is out of sync (audit table dropped,
    -- audit name taken) must not break or lock DDL on unrelated tables.
    -- ----------------------------------------------------------------
    FOR mon IN
        SELECT mt.* FROM pgaudix.monitored_tables mt
        WHERE mt.source_oid = ANY (v_affected_tables)
           OR mt.audit_oid = ANY (v_affected_tables)
        ORDER BY mt.id
    LOOP
        -- Current source location (by OID — authoritative across renames)
        SELECT n.nspname, c.relname
        INTO v_new_schema, v_new_table
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid
        WHERE c.oid = mon.source_oid;

        -- Source dropped — drop_cleanup will remove the row
        CONTINUE WHEN v_new_schema IS NULL;

        -- Not our table (stale OID reused after a restore): leave it alone
        CONTINUE WHEN NOT pgaudix.is_source_of(mon.source_oid, mon.audit_schema, mon.audit_table);

        -- Current audit-table location (by OID — survives schema/table renames
        -- and tells us where the audit table ACTUALLY is, which differs between
        -- ALTER SCHEMA RENAME and ALTER TABLE SET SCHEMA, bug #2)
        SELECT n.nspname, c.relname
        INTO v_cur_audit_schema, v_cur_audit_name
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid
        WHERE c.oid = mon.audit_oid;

        -- Audit table gone: nothing to rename; status() reports it and a
        -- direct ALTER of the source raises below
        CONTINUE WHEN v_cur_audit_schema IS NULL;

        -- Raises if the new source name leaves no room for the suffix
        v_new_audit := pgaudix.audit_name(v_new_table);

        -- A pinned audit table stays in whatever schema it is in now (moved
        -- or renamed along with its schema); otherwise it follows the source
        v_new_audit_schema := CASE WHEN mon.audit_schema_pinned
                                   THEN v_cur_audit_schema ELSE v_new_schema END;

        -- Nothing changed: source name/schema and audit name/schema all match
        -- the catalog and the registration
        IF v_new_schema = mon.source_schema AND v_new_table = mon.source_table
           AND v_cur_audit_schema = v_new_audit_schema
           AND v_cur_audit_name   = v_new_audit
           AND mon.audit_schema   = v_new_audit_schema
           AND mon.audit_table    = v_new_audit THEN
            CONTINUE;
        END IF;

        -- The new name must be free. A stale registration of it (source lost
        -- on a restore) may still own an audit table with history: adopting
        -- that name would leave two rows claiming one table. A relation
        -- already using the new audit name is refused for the same reason,
        -- with a clearer message than the RENAME's own.
        IF EXISTS (
            SELECT 1 FROM pgaudix.monitored_tables o
            WHERE o.id <> mon.id
              AND (o.source_schema, o.source_table) = (v_new_schema, v_new_table)
        ) THEN
            RAISE EXCEPTION 'pgaudix: cannot rename %.% to %.%: a stale registration of that name exists (its source table was not found); run pgaudix.disable(%) first',
                mon.source_schema, mon.source_table, v_new_schema, v_new_table,
                quote_literal(format('%I.%I', v_new_schema, v_new_table));
        END IF;
        IF EXISTS (
            SELECT 1 FROM pg_catalog.pg_class c
            JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid
            WHERE n.nspname = v_new_audit_schema AND c.relname = v_new_audit
              AND c.oid <> mon.audit_oid
        ) THEN
            RAISE EXCEPTION 'pgaudix: cannot rename %.% to %.%: audit table %.% already exists',
                mon.source_schema, mon.source_table, v_new_schema, v_new_table,
                v_new_audit_schema, v_new_audit;
        END IF;

        -- Move an unpinned audit table into the source's (possibly new) schema.
        -- Required for ALTER TABLE ... SET SCHEMA, where only the source moves
        -- (bug #2). For ALTER SCHEMA RENAME the audit table already moved with
        -- the schema, so this is a no-op.
        IF v_cur_audit_schema <> v_new_audit_schema THEN
            EXECUTE format(
                'ALTER TABLE %I.%I SET SCHEMA %I',
                v_cur_audit_schema, v_cur_audit_name, v_new_audit_schema
            );
            v_cur_audit_schema := v_new_audit_schema;
        END IF;

        -- Rename the audit table to track a source RENAME
        IF v_cur_audit_name IS NOT NULL AND v_cur_audit_name <> v_new_audit THEN
            EXECUTE format(
                'ALTER TABLE %I.%I RENAME TO %I',
                v_cur_audit_schema, v_cur_audit_name, v_new_audit
            );
        END IF;

        -- Recreate triggers so their argument points at the current audit name
        EXECUTE format(
            'DROP TRIGGER IF EXISTS pgaudix_audit_trigger ON %I.%I',
            v_new_schema, v_new_table
        );

        v_new_tgarg := pgaudix.audit_tgarg(v_new_audit_schema, v_new_audit);

        EXECUTE format(
            'CREATE TRIGGER pgaudix_audit_trigger '
            'AFTER INSERT OR UPDATE OR DELETE ON %I.%I '
            'FOR EACH ROW EXECUTE FUNCTION pgaudix.audit_trigger(%L)',
            v_new_schema, v_new_table, v_new_tgarg
        );
        EXECUTE format(
            'ALTER TABLE %I.%I ENABLE ALWAYS TRIGGER pgaudix_audit_trigger',
            v_new_schema, v_new_table
        );

        EXECUTE format(
            'DROP TRIGGER IF EXISTS pgaudix_truncate_trigger ON %I.%I',
            v_new_schema, v_new_table
        );

        EXECUTE format(
            'CREATE TRIGGER pgaudix_truncate_trigger '
            '%s TRUNCATE ON %I.%I '
            'FOR EACH STATEMENT EXECUTE FUNCTION pgaudix.truncate_trigger(%L, %L)',
            (SELECT CASE WHEN c.relkind = 'p' THEN 'BEFORE' ELSE 'AFTER' END
             FROM pg_catalog.pg_class c WHERE c.oid = mon.source_oid),
            v_new_schema, v_new_table, v_new_audit_schema, v_new_audit
        );
        EXECUTE format(
            'ALTER TABLE %I.%I ENABLE ALWAYS TRIGGER pgaudix_truncate_trigger',
            v_new_schema, v_new_table
        );

        UPDATE pgaudix.monitored_tables
        SET source_schema = v_new_schema, source_table = v_new_table,
            audit_schema = v_new_audit_schema, audit_table = v_new_audit
        WHERE id = mon.id;

        RAISE NOTICE 'pgaudix: synchronized audit registration to %.%',
            v_new_audit_schema, v_new_audit;
    END LOOP;

    -- Reconcile per-leaf TRUNCATE triggers: covers RENAME / SET SCHEMA of a
    -- partitioned root (new audit name), ATTACH / DETACH PARTITION and
    -- CREATE TABLE ... PARTITION OF. Only when the command touched a monitored
    -- partitioned root or a table under one (walking up pg_inherits from the
    -- affected tables is cheap; scanning every monitored tree on every ALTER
    -- TABLE in the database is not).
    IF EXISTS (
        WITH RECURSIVE up(relid) AS (
            SELECT relid FROM unnest(v_affected_tables || v_created_tables) AS t(relid)
            UNION
            SELECT i.inhparent
            FROM pg_catalog.pg_inherits i
            JOIN up ON i.inhrelid = up.relid
        )
        SELECT 1
        FROM up
        JOIN pgaudix.monitored_tables mt ON mt.source_oid = up.relid
        JOIN pg_catalog.pg_class c ON c.oid = mt.source_oid
        WHERE c.relkind = 'p'
    ) THEN
        PERFORM pgaudix.sync_partition_triggers();
    END IF;

    -- Sync every monitored table among the altered ones and their descendants
    FOR cmd IN
        SELECT relid AS objid FROM unnest(v_altered_tables) AS t(relid) ORDER BY relid
    LOOP
        -- Resolve source OID
        v_source_oid := cmd.objid;

        -- Block direct ALTER on audit tables (M3) — match by stored OID
        IF EXISTS (
            SELECT 1 FROM pgaudix.monitored_tables mt
            WHERE mt.audit_oid = v_source_oid
        ) THEN
            RAISE WARNING 'pgaudix: direct ALTER on audit table is not recommended — changes may be overwritten by DDL sync';
            CONTINUE;
        END IF;

        -- Look up monitored table by OID (H2). After the pre-pass above,
        -- mon.source_schema / source_table reflect the current names.
        SELECT mt.*
        INTO mon
        FROM pgaudix.monitored_tables mt
        WHERE mt.source_oid = v_source_oid;

        IF NOT FOUND THEN
            CONTINUE;
        END IF;

        -- A registered OID that was reused by another relation after a
        -- restore (and could not be healed because the real source lost its
        -- trigger) must not have its columns mirrored into the audit table.
        IF NOT pgaudix.is_source_of(v_source_oid, mon.audit_schema, mon.audit_table) THEN
            RAISE WARNING 'pgaudix: %.% is registered but carries no pgaudix_audit_trigger; DDL not synced to the audit table',
                mon.source_schema, mon.source_table;
            CONTINUE;
        END IF;

        v_audit_fqn := format('%I.%I', mon.audit_schema, mon.audit_table);

        -- Resolve audit table OID (authoritative, stored at enable time)
        v_audit_oid := mon.audit_oid;

        IF v_audit_oid IS NULL
           OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_class WHERE oid = v_audit_oid) THEN
            RAISE EXCEPTION 'pgaudix: audit table %.% is missing — cannot sync DDL',
                mon.audit_schema, mon.audit_table;
        END IF;

        -- The offset between source and audit attnums is the attnum of the
        -- last metadata column (audit_app_user_ip)
        SELECT a.attnum INTO v_offset
        FROM pg_catalog.pg_attribute a
        WHERE a.attrelid = v_audit_oid
          AND a.attname = 'audit_app_user_ip'
          AND NOT a.attisdropped;

        IF v_offset IS NULL THEN
            RAISE EXCEPTION 'pgaudix: audit table % is corrupted (audit_app_user_ip column missing) — cannot sync DDL',
                v_audit_fqn;
        END IF;

        -- A source column cannot take the name of an audit metadata column:
        -- it could not be mirrored. Reject with a clear message instead of the
        -- generic "column already exists" from the audit table.
        FOR cur IN
            SELECT a.attname
            FROM pg_catalog.pg_attribute a
            WHERE a.attrelid = v_source_oid
              AND a.attnum > 0
              AND NOT a.attisdropped
              AND a.attname = ANY (pgaudix.reserved_columns())
            ORDER BY a.attnum
        LOOP
            RAISE EXCEPTION 'pgaudix: column name "%" is reserved for audit metadata and cannot be used in audited table %.%',
                cur.attname, mon.source_schema, mon.source_table;
        END LOOP;

        -- An audit table restored out of alignment (from a dump taken with
        -- pgaudix older than 1.2.1) can only be rebuilt: synced by attnum,
        -- the passes below would mix up the history of its columns. On a
        -- restore trigger_check() keeps the DML trigger off such a table.
        PERFORM pgaudix.check_alignment(v_source_oid, v_audit_oid);

        v_rebuild := pgaudix.rebuild_hint(mon.source_schema, mon.source_table);

        v_dropped_cols := '{}';
        v_renamed_from := '{}';
        v_renamed_to   := '{}';

        -- --------------------------------------------------------
        -- Detect DROPPED columns (before ADDED: a single ALTER TABLE may
        -- DROP a column and ADD one with the same name, and PostgreSQL runs
        -- the DROP first, so the audit table must free the name first)
        -- --------------------------------------------------------
        FOR cur IN
            SELECT aud.attnum, aud.attname
            FROM pg_catalog.pg_attribute aud
            WHERE aud.attrelid = v_audit_oid
              AND aud.attnum > v_offset
              AND NOT aud.attisdropped
              AND NOT EXISTS (
                  SELECT 1 FROM pg_catalog.pg_attribute a
                  WHERE a.attrelid = v_source_oid
                    AND a.attnum = aud.attnum - v_offset
                    AND NOT a.attisdropped
              )
            ORDER BY aud.attnum
        LOOP
            EXECUTE format(
                'ALTER TABLE %s DROP COLUMN IF EXISTS %I',
                v_audit_fqn, cur.attname
            );
            v_dropped_cols := v_dropped_cols || cur.attname;
        END LOOP;

        -- --------------------------------------------------------
        -- Detect ADDED columns (in attnum order, so the audit table's new
        -- attnums line up with the source's regardless of the scan plan).
        -- A dropped attribute at the source column's slot is not a mirror
        -- of it: the DML trigger would fail on the missing column.
        -- --------------------------------------------------------
        FOR cur IN
            SELECT a.attnum, a.attname,
                   pgaudix.audit_type(a.atttypid, a.atttypmod) AS atttype
            FROM pg_catalog.pg_attribute a
            WHERE a.attrelid = v_source_oid
              AND a.attnum > 0
              AND NOT a.attisdropped
              AND NOT EXISTS (
                  SELECT 1 FROM pg_catalog.pg_attribute aud
                  WHERE aud.attrelid = v_audit_oid
                    AND aud.attnum = a.attnum + v_offset
                    AND NOT aud.attisdropped
              )
            ORDER BY a.attnum
        LOOP
            -- A virtual generated column (PG18+) is added like any other: the
            -- C trigger never writes it, so it stays NULL, but as a live column
            -- it keeps the attnum alignment across pg_dump/restore.
            EXECUTE format(
                'ALTER TABLE %s ADD COLUMN %I %s',
                v_audit_fqn, cur.attname, cur.atttype
            );

            -- The new column must land on the source column's slot, or the
            -- attnum mapping that drives RENAME / TYPE detection is lost for
            -- good (attnums are never recycled). The slot is taken when a
            -- column was added and dropped, or a mirrored column dropped,
            -- directly on the audit table. Refuse the DDL rather than leave a
            -- misaligned mirror whose columns would later be renamed astray.
            IF (SELECT aud.attnum FROM pg_catalog.pg_attribute aud
                WHERE aud.attrelid = v_audit_oid AND aud.attname = cur.attname
                  AND NOT aud.attisdropped) <> cur.attnum + v_offset THEN
                RAISE EXCEPTION 'pgaudix: audit table % is out of alignment with %.%: column % cannot take attnum % (the slot belongs to a column dropped directly from the audit table); %',
                    v_audit_fqn, mon.source_schema, mon.source_table,
                    cur.attname, cur.attnum + v_offset, v_rebuild;
            END IF;
        END LOOP;

        -- --------------------------------------------------------
        -- Detect RENAMED columns
        -- --------------------------------------------------------
        FOR cur IN
            SELECT a.attnum, a.attname AS new_name,
                   aud.attname AS old_name
            FROM pg_catalog.pg_attribute a
            JOIN pg_catalog.pg_attribute aud
              ON aud.attrelid = v_audit_oid
             AND aud.attnum = a.attnum + v_offset
             AND NOT aud.attisdropped
            WHERE a.attrelid = v_source_oid
              AND a.attnum > 0
              AND NOT a.attisdropped
              AND a.attname != aud.attname
            ORDER BY a.attnum
        LOOP
            EXECUTE format(
                'ALTER TABLE %s RENAME COLUMN %I TO %I',
                v_audit_fqn, cur.old_name, cur.new_name
            );
            v_renamed_from := v_renamed_from || cur.old_name;
            v_renamed_to   := v_renamed_to   || cur.new_name;
        END LOOP;

        -- --------------------------------------------------------
        -- Detect TYPE CHANGES
        -- --------------------------------------------------------
        FOR cur IN
            SELECT p.attnum, p.attname, p.new_type, p.audit_type
            FROM (
                -- audit_type() walks pg_type recursively: evaluate it once
                -- per column pair (OFFSET 0 keeps the planner from inlining
                -- the subquery and repeating the calls in the filter)
                SELECT a.attnum, a.attname,
                       pgaudix.audit_type(a.atttypid, a.atttypmod)     AS new_type,
                       pgaudix.audit_type(aud.atttypid, aud.atttypmod) AS audit_type
                FROM pg_catalog.pg_attribute a
                JOIN pg_catalog.pg_attribute aud
                  ON aud.attrelid = v_audit_oid
                 AND aud.attnum = a.attnum + v_offset
                 AND NOT aud.attisdropped
                WHERE a.attrelid = v_source_oid
                  AND a.attnum > 0
                  AND NOT a.attisdropped
                  AND a.attname = aud.attname
                  -- A text audit column accepts any value through the
                  -- assignment cast the C trigger relies on, so it is never
                  -- narrowed or changed again (this is also the fallback
                  -- type used below).
                  AND aud.atttypid <> 'pg_catalog.text'::regtype
                OFFSET 0
            ) p
            WHERE p.new_type != p.audit_type
            ORDER BY p.attnum
        LOOP
            -- The audit table is an append-only log holding historical values the
            -- source no longer has. Mirror the type change with an explicit cast
            -- (the user's USING expression is not available here). If history is
            -- incompatible with the new type, degrade the audit column to text:
            -- history is preserved (as text) and the DML trigger, which binds
            -- parameters with the source's current type, keeps working (bug #3).
            BEGIN
                EXECUTE format(
                    'ALTER TABLE %s ALTER COLUMN %I TYPE %s USING %I::%s',
                    v_audit_fqn, cur.attname, cur.new_type, cur.attname, cur.new_type
                );
            EXCEPTION WHEN OTHERS THEN
                RAISE WARNING 'pgaudix: could not change audit column %.% from % to % (%); converting it to text so history is preserved and auditing keeps working',
                    v_audit_fqn, cur.attname, cur.audit_type, cur.new_type, SQLERRM;
                EXECUTE format(
                    'ALTER TABLE %s ALTER COLUMN %I TYPE pg_catalog.text USING %I::pg_catalog.text',
                    v_audit_fqn, cur.attname, cur.attname
                );
            END;
        END LOOP;

        -- --------------------------------------------------------
        -- Keep the UPDATE filter in step: an ignored column that was
        -- renamed stays ignored under its new name, a dropped one leaves the
        -- list (a column added later with that name is not ignored). The
        -- rename / drop names are the audit table's, which mirror the
        -- source's; all renames are applied in one pass so a swap of names
        -- maps correctly. Any name that is still not a column of the source
        -- (a mirrored column renamed by hand, so the rename was seen under
        -- the wrong old name) leaves the list too: a stale name would apply
        -- to a column added with it later.
        -- The row is locked and read again: mon comes from this statement's
        -- snapshot, and a set_ignore_columns() committed since must not be
        -- overwritten or missed (READ COMMITTED sees it now; REPEATABLE READ
        -- fails with a serialization error instead of losing it).
        -- The ALTER on the source already invalidated the cached filters.
        -- --------------------------------------------------------
        SELECT mt.ignore_columns INTO v_ignore
        FROM pgaudix.monitored_tables mt
        WHERE mt.id = mon.id
        FOR UPDATE;

        IF v_ignore IS NOT NULL THEN
            v_new_ignore := ARRAY(
                SELECT coalesce(r.new_name, x.col)
                FROM unnest(v_ignore) WITH ORDINALITY AS x(col, ord)
                LEFT JOIN unnest(v_renamed_from, v_renamed_to) AS r(old_name, new_name)
                  ON r.old_name = x.col
                WHERE x.col <> ALL (v_dropped_cols)
                  AND EXISTS (
                      SELECT 1 FROM pg_catalog.pg_attribute a
                      WHERE a.attrelid = v_source_oid
                        AND a.attname = coalesce(r.new_name, x.col)
                        AND a.attnum > 0 AND NOT a.attisdropped
                  )
                ORDER BY x.ord
            );
            IF v_new_ignore IS DISTINCT FROM v_ignore THEN
                UPDATE pgaudix.monitored_tables SET ignore_columns = v_new_ignore
                WHERE id = mon.id;
            END IF;
        END IF;

    END LOOP;

    -- Release the recursion guard so later statements in the same transaction
    -- are synced normally (bug #1). On error the transaction rollback removes
    -- the row, so this success-path delete is sufficient.
    DELETE FROM pgaudix.ddl_guard WHERE pid = pg_backend_pid();
END;
$func$;

-- Create the event trigger
CREATE EVENT TRIGGER pgaudix_ddl_sync
    ON ddl_command_end
    WHEN TAG IN ('ALTER TABLE', 'ALTER SCHEMA', 'CREATE TABLE', 'ALTER TYPE',
                 'ALTER VIEW', 'ALTER FOREIGN TABLE', 'ALTER MATERIALIZED VIEW',
                 'ALTER INDEX', 'ALTER SEQUENCE')
    EXECUTE FUNCTION pgaudix.ddl_sync();

-- The DML and TRUNCATE triggers are ENABLE ALWAYS so auditing keeps working
-- under session_replication_role = 'replica'; DDL sync must follow, otherwise
-- an ALTER in that mode desyncs the audit table and later DML fails.
ALTER EVENT TRIGGER pgaudix_ddl_sync ENABLE ALWAYS;

-- ============================================================
-- DROP cleanup: drop the audit table and the registry row when the
-- source table is dropped (A3)
-- ============================================================
-- The audit table lives and dies with its source: without it, a table
-- recreated with the same name could never be audited again (enable()
-- refuses to reuse an existing audit table).

CREATE FUNCTION pgaudix.drop_cleanup()
RETURNS event_trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pgaudix, pg_catalog, pg_temp
AS $func$
DECLARE
    obj    record;
    mon    record;
    col    record;
    v_held boolean := false;
BEGIN
    -- Drops issued by enable()/ddl_sync() themselves (triggers, gap columns)
    -- never remove a source table; healing in the middle of their work would
    -- see half-renamed objects.
    IF EXISTS (SELECT 1 FROM pgaudix.ddl_guard WHERE pid = pg_backend_pid()) THEN
        RETURN;
    END IF;

    -- Re-bind rows whose OIDs went stale (pg_dump/restore) before matching, so
    -- a stale OID that was reused by the table being dropped is re-resolved to
    -- the real source instead of deregistering it.
    PERFORM pgaudix.heal_registry();

    -- A column of a monitored table dropped by this command leaves its
    -- UPDATE filter. ALTER TABLE ... DROP COLUMN is also handled by
    -- ddl_sync(), but DROP TYPE / DOMAIN / EXTENSION ... CASCADE drops
    -- columns with no ALTER TABLE event: the name would stay in the list and
    -- silently apply to a column added (or renamed) to it later.
    UPDATE pgaudix.monitored_tables mt
    SET ignore_columns = ARRAY(
        SELECT x.col
        FROM unnest(mt.ignore_columns) WITH ORDINALITY AS x(col, ord)
        WHERE x.col <> ALL (d.cols)
        ORDER BY x.ord
    )
    FROM (
        SELECT o.objid, array_agg(o.address_names[3]::pg_catalog.name) AS cols
        FROM pg_event_trigger_dropped_objects() o
        WHERE o.object_type = 'table column'
        GROUP BY o.objid
    ) d
    WHERE mt.source_oid = d.objid
      AND mt.ignore_columns && d.cols;

    -- The same columns, and their mirrors. The mirror of a domain column has
    -- the domain's base type, and mirrors carry no collation and no
    -- generation expression, so DROP DOMAIN / COLLATION / FUNCTION ...
    -- CASCADE drops the source column and leaves its mirror live. Left in
    -- place until the next DDL on the table, a pg_dump/restore in between
    -- restored an audit table out of alignment (see check_alignment()). The
    -- mirror is the live audit column on the dropped column's slot that
    -- carries its name; one that does not is not its mirror (the audit table
    -- is out of alignment, or a mirror was renamed by hand) and is left to
    -- ddl_sync(). ALTER TABLE ... DROP COLUMN gets here first too, which
    -- leaves ddl_sync() nothing to drop.
    FOR col IN
        SELECT aud.attrelid::regclass AS audit_table, aud.attname
        FROM pg_event_trigger_dropped_objects() o
        JOIN pgaudix.monitored_tables mt ON mt.source_oid = o.objid
        JOIN pg_catalog.pg_attribute off
          ON off.attrelid = mt.audit_oid
         AND off.attname = 'audit_app_user_ip'
         AND NOT off.attisdropped
        JOIN pg_catalog.pg_attribute aud
          ON aud.attrelid = mt.audit_oid
         AND aud.attnum = o.objsubid + off.attnum
         AND aud.attname = o.address_names[3]
         AND NOT aud.attisdropped
        WHERE o.object_type = 'table column'
          AND pgaudix.is_source_of(mt.source_oid, mt.audit_schema, mt.audit_table)
        ORDER BY mt.id, aud.attnum
    LOOP
        -- Keeps ddl_sync() and this function out of the ALTER's own events
        IF NOT v_held THEN
            INSERT INTO pgaudix.ddl_guard (pid) VALUES (pg_backend_pid());
            v_held := true;
        END IF;
        EXECUTE format('ALTER TABLE %s DROP COLUMN %I', col.audit_table, col.attname);
    END LOOP;

    IF v_held THEN
        DELETE FROM pgaudix.ddl_guard WHERE pid = pg_backend_pid();
    END IF;

    -- Only a table that carried the pgaudix DML trigger was a source; the
    -- trigger is dropped, and reported, along with its table. An unrelated
    -- table that merely carried the name of a stale registration (source
    -- lost on a restore, source_oid NULL) must not take that registration's
    -- audit table, and its history, down with it.
    FOR obj IN
        SELECT o.objid, o.schema_name, o.object_name
        FROM pg_event_trigger_dropped_objects() o
        WHERE o.object_type = 'table'
          AND EXISTS (
              SELECT 1 FROM pg_event_trigger_dropped_objects() d
              WHERE d.object_type = 'trigger'
                AND d.address_names = ARRAY[o.schema_name, o.object_name, 'pgaudix_audit_trigger']
          )
    LOOP
        -- The dropped table must carry the registered name (ddl_sync keeps
        -- the registered names equal to pg_class, so a registered OID that
        -- was reused by a differently named table after a restore never
        -- matches) and either the registered OID or none: heal_registry()
        -- just found no relation for the row, which is what a dropped source
        -- looks like. A registered OID that still exists belongs to a
        -- different, live relation, and its row stays.
        FOR mon IN
            SELECT mt.*
            FROM pgaudix.monitored_tables mt
            WHERE (mt.source_schema, mt.source_table) = (obj.schema_name, obj.object_name)
              AND (mt.source_oid = obj.objid OR mt.source_oid IS NULL)
        LOOP
            -- Drop the audit table if it still exists (a DROP SCHEMA ... CASCADE
            -- may have removed it in the same statement)
            IF EXISTS (SELECT 1 FROM pg_catalog.pg_class c WHERE c.oid = mon.audit_oid) THEN
                EXECUTE format('DROP TABLE IF EXISTS %s', mon.audit_oid::regclass);
            END IF;

            DELETE FROM pgaudix.monitored_tables WHERE id = mon.id;
        END LOOP;
    END LOOP;
END;
$func$;

CREATE EVENT TRIGGER pgaudix_drop_cleanup
    ON sql_drop
    EXECUTE FUNCTION pgaudix.drop_cleanup();

ALTER EVENT TRIGGER pgaudix_drop_cleanup ENABLE ALWAYS;

-- ============================================================
-- Trigger check: no DML trigger over an audit table out of alignment
-- ============================================================
-- See check_alignment(). A restore creates each trigger, then makes it
-- ENABLE ALWAYS: pg_restore sends both statements in one transaction, psql
-- runs a plain-text dump one statement at a time. Refusing the CREATE
-- TRIGGER leaves the table unaudited either way. enable() and ddl_sync()
-- create the trigger with the guard row held, on an audit table they keep
-- in line.

CREATE FUNCTION pgaudix.trigger_check()
RETURNS event_trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pgaudix, pg_catalog, pg_temp
AS $func$
DECLARE
    trg record;
BEGIN
    IF EXISTS (SELECT 1 FROM pgaudix.ddl_guard WHERE pid = pg_backend_pid()) THEN
        RETURN;
    END IF;

    -- The registration is found by the source's name (after a restore the
    -- registered OIDs are stale) and confirmed by the trigger's argument,
    -- the audit table by its registered name.
    FOR trg IN
        SELECT t.tgrelid, ac.oid AS audit_oid
        FROM pg_event_trigger_ddl_commands() dc
        JOIN pg_catalog.pg_trigger t ON t.oid = dc.objid
        JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        JOIN pgaudix.monitored_tables mt
          ON (mt.source_schema, mt.source_table) = (n.nspname, c.relname)
        JOIN pg_catalog.pg_namespace an ON an.nspname = mt.audit_schema
        JOIN pg_catalog.pg_class ac
          ON ac.relnamespace = an.oid
         AND ac.relname = mt.audit_table
        WHERE dc.object_type = 'trigger'
          AND t.tgname = 'pgaudix_audit_trigger'
          AND pgaudix.is_source_of(t.tgrelid, mt.audit_schema, mt.audit_table)
    LOOP
        PERFORM pgaudix.check_alignment(trg.tgrelid, trg.audit_oid);
    END LOOP;
END;
$func$;

CREATE EVENT TRIGGER pgaudix_trigger_check
    ON ddl_command_end
    WHEN TAG IN ('CREATE TRIGGER')
    EXECUTE FUNCTION pgaudix.trigger_check();

-- A restore under session_replication_role = 'replica' too
ALTER EVENT TRIGGER pgaudix_trigger_check ENABLE ALWAYS;

-- ============================================================
-- Privileges
-- ============================================================
-- Every function runs as the extension owner (SECURITY DEFINER) or is an
-- internal helper, so none of them may be executable by PUBLIC:
--   * enable()/disable()/set_ignore_columns()/status(): grant EXECUTE to
--     trusted roles; all but status() additionally require the caller to own
--     the table.
--   * audit_trigger()/truncate_trigger(): only enable() creates triggers on
--     them. Trigger execution does not check EXECUTE, so revoking keeps the
--     triggers working while preventing anyone from attaching these functions
--     to their own tables to forge rows in another table's audit log.
REVOKE EXECUTE ON FUNCTION
    pgaudix.enable(regclass),
    pgaudix.enable(regclass, name),
    pgaudix.enable(regclass, name, name[]),
    pgaudix.set_ignore_columns(regclass, name[]),
    pgaudix.disable(regclass, boolean),
    pgaudix.status(),
    pgaudix.audit_trigger(),
    pgaudix.truncate_trigger(),
    pgaudix.ddl_sync(),
    pgaudix.drop_cleanup(),
    pgaudix.trigger_check(),
    pgaudix.heal_registry(),
    pgaudix.sync_partition_triggers(),
    pgaudix.check_table_owner(regclass),
    pgaudix.invoker(),
    pgaudix.audit_type(oid, integer),
    pgaudix.reserved_columns(),
    pgaudix.audit_name(name),
    pgaudix.audit_tgarg(name, name),
    pgaudix.is_source_of(oid, name, name),
    pgaudix.rebuild_hint(name, name),
    pgaudix.check_alignment(oid, oid),
    pgaudix.invalidate_plan_cache(regclass),
    pgaudix.column_attnum(regclass, name),
    pgaudix.ignore_columns_of(regclass, name[])
FROM PUBLIC;
