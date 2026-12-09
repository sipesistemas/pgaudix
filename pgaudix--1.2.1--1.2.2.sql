-- pgaudix: upgrade from 1.2.1 to 1.2.2
--
-- Bug fix, no change to the API or to the registry:
--   * The rebuild advice of the alignment errors (an audit table restored
--     out of alignment from a dump taken with pgaudix older than 1.2.1, or
--     a slot dropped directly from the audit table) gave pgaudix.enable()
--     only the table: an audit table kept in a schema of its own was
--     rebuilt next to its source, and the UPDATE filter was lost. The
--     advice now gives the call that registers the table as it was.
--
-- Works with the 1.2.1 library; the 1.2.2 library is the same code.

\echo Use "ALTER EXTENSION pgaudix UPDATE TO '1.2.2'" to load this file. \quit

CREATE OR REPLACE FUNCTION pgaudix.rebuild_hint(p_schema name, p_table name)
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
