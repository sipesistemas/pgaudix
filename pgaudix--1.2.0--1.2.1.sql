-- pgaudix: upgrade from 1.2.0 to 1.2.1
--
-- Bug fixes, no change to the API or to the registry:
--   * DROP DOMAIN / COLLATION / FUNCTION ... CASCADE dropped a source column
--     and left its mirror live in the audit table; a pg_dump/restore taken
--     before the next DDL on the table restored the audit table out of
--     alignment, and the DDL sync then mixed up the history of its columns.
--     drop_cleanup() now drops the mirror with the column, and this script
--     drops the mirrors such a DROP left behind. An audit table restored out
--     of alignment from an older dump is left as it is: the new event
--     trigger pgaudix_trigger_check refuses the table's DML trigger, so the
--     table stays unaudited until it is rebuilt (check_alignment()).
--   * pg_restore -j deadlocked: concurrent heal_registry() calls updated
--     overlapping registry rows in different orders. They are serialized.
--   * set_ignore_columns() on a NULL or missing table failed with a syntax
--     error.
--
-- Works with the 1.2.0 library; the 1.2.1 library is the same code.

\echo Use "ALTER EXTENSION pgaudix UPDATE TO '1.2.1'" to load this file. \quit

CREATE FUNCTION pgaudix.rebuild_hint(p_schema name, p_table name)
RETURNS text
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $func$
    SELECT pg_catalog.format(
        'run pgaudix.disable(%1$s) (the audit table is kept), rename the audit table to keep its history, then run pgaudix.enable(%1$s) to rebuild it',
        pg_catalog.quote_literal(pg_catalog.format('%I.%I', p_schema, p_table)))
$func$;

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

REVOKE EXECUTE ON FUNCTION
    pgaudix.rebuild_hint(name, name),
    pgaudix.check_alignment(oid, oid),
    pgaudix.trigger_check()
FROM PUBLIC;

CREATE OR REPLACE FUNCTION pgaudix.heal_registry()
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

CREATE OR REPLACE FUNCTION pgaudix.set_ignore_columns(target_table regclass, ignore_columns name[])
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

CREATE OR REPLACE FUNCTION pgaudix.ddl_sync()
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

CREATE OR REPLACE FUNCTION pgaudix.drop_cleanup()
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

-- Mirrors left live by a column dropped through DROP DOMAIN / COLLATION /
-- FUNCTION ... CASCADE under an older version: the audit column on the slot
-- of a dropped source column. ddl_sync() would drop it on the next DDL on
-- the table, as it drops the mirror of any dropped column (with its
-- history); until then a pg_dump/restore would restore the audit table out
-- of alignment.
DO $upgrade$
DECLARE
    col record;
BEGIN
    -- Keeps ddl_sync() and drop_cleanup() out of the ALTERs below
    INSERT INTO pgaudix.ddl_guard (pid) VALUES (pg_backend_pid());

    FOR col IN
        SELECT mt.audit_oid::regclass AS audit_table, aud.attname,
               mt.source_schema, mt.source_table
        FROM pgaudix.monitored_tables mt
        JOIN pg_catalog.pg_attribute off
          ON off.attrelid = mt.audit_oid
         AND off.attname = 'audit_app_user_ip'
         AND NOT off.attisdropped
        JOIN pg_catalog.pg_attribute aud
          ON aud.attrelid = mt.audit_oid
         AND aud.attnum > off.attnum
         AND NOT aud.attisdropped
        JOIN pg_catalog.pg_attribute src
          ON src.attrelid = mt.source_oid
         AND src.attnum = aud.attnum - off.attnum
         AND src.attisdropped
        WHERE pgaudix.is_source_of(mt.source_oid, mt.audit_schema, mt.audit_table)
        ORDER BY mt.id, aud.attnum
    LOOP
        -- A WARNING: the update drops audit history, and ALTER EXTENSION
        -- hides NOTICEs
        RAISE WARNING 'pgaudix: dropping column % of audit table % and its history: the column no longer exists in %.%',
            col.attname, col.audit_table, col.source_schema, col.source_table;
        EXECUTE format('ALTER TABLE %s DROP COLUMN %I', col.audit_table, col.attname);
    END LOOP;

    DELETE FROM pgaudix.ddl_guard WHERE pid = pg_backend_pid();
END
$upgrade$;
