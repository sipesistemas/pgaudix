# pgaudix — PostgreSQL Native Audit Extension

## Project Overview

Native C PostgreSQL extension for automatic table auditing using PGXS build system.

## Architecture

- **Hybrid C + PL/pgSQL**: C for DML trigger (performance), PL/pgSQL for API and DDL event trigger (maintainability)
- **Storage model**: Single copy of mirrored columns. One row per operation with current values. Operations: `I` (insert), `U` (update, new values), `D` (delete, old values), `T` (truncate, NULL data).
- **DDL sync**: Event trigger on `ddl_command_end` (tags `ALTER TABLE`, `ALTER SCHEMA`, `CREATE TABLE`, `ALTER TYPE`, plus `ALTER VIEW` / `FOREIGN TABLE` / `MATERIALIZED VIEW` / `INDEX` / `SEQUENCE`, which can rename a plain table or its columns and count as ALTER TABLE when the object is a table; an `ALTER TYPE ... CASCADE` of a composite type counts as an ALTER of the typed tables built on it) compares source `pg_attribute` against audit `pg_attribute` using attnum offset to detect DROP/ADD/RENAME/TYPE CHANGE (in that order, by attnum). Altered tables are expanded to their inheritance children and partitions. Audit table attnums are aligned with source via gap fillers in `enable()`. Virtual generated columns (PG18+) are mirrored as live, always-NULL columns so the alignment survives pg_dump/restore (dropped slots are not dumped). Uses OID-based lookup for RENAME TABLE support; `heal_registry()` re-resolves OIDs by name after pg_dump/restore, treating an OID whose current name differs from the registered one as stale (OID reuse); healers are serialized (`LOCK ... SHARE ROW EXCLUSIVE` on the registry, taken only when a row needs healing, then the rows are read again), since concurrent ones (`pg_restore -j`) deadlocked. A relation is the source of a registry row iff `is_source_of()` holds: it carries `pgaudix_audit_trigger` (not a partition clone) whose argument names that row's audit table; by-name re-binding requires it, and a stale OID is kept only while it still holds (RENAME / SET SCHEMA in progress), otherwise `source_oid` becomes NULL (orphan row: `enable()` of that name, or a RENAME onto it, refuses until `disable()` removes it). `audit_oid` is kept while the relation looks like an audit table that no other row registered under its current name. Rows are released (set to NULL) before re-assignment so swapped OIDs do not trip the UNIQUE. `ddl_sync()`, the pre-pass and `disable()` never act on a registered OID whose relation is not its source. `drop_cleanup()` only deregisters a dropped table that carried `pgaudix_audit_trigger` (reported among the dropped objects) under the registered name, so an unrelated table that took an orphan's name never drops the orphan's audit table. It also drops the mirror of every source column reported dropped (the live audit column on its slot that carries its name): `DROP DOMAIN / COLLATION / FUNCTION ... CASCADE` drops a source column with no ALTER TABLE event and does not reach the mirror (base type, no collation, no generation expression); left live, a dump/restore restored the audit table out of alignment. An audit table restored that way from an older dump (`check_alignment()`: a live mirror past the source's last attnum, and a mirror on another column's slot) would get its columns' history mixed up if synced by attnum: `trigger_check()` (event trigger `pgaudix_trigger_check`, tag `CREATE TRIGGER`) refuses the source's DML trigger, so a restore (pg_restore or psql alike) leaves the table unaudited and its audit table untouched until it is rebuilt (with the trigger in place, adding, renaming or dropping a column would hide the misalignment from any later check). `ddl_sync()` runs the same check. A new source column whose audit slot is a dropped attribute (audit table altered by hand) makes `ddl_sync()` refuse the DDL: the mirror cannot be realigned, only rebuilt. Type changes use an explicit cast and fall back to `text`; domains, and arrays of domains, are mirrored with their base type (`audit_type()`). Per-partition TRUNCATE triggers are reconciled by `sync_partition_triggers()`, only when the command touched a monitored partition tree.
- **Not supported: partitioned tables and table inheritance.** `enable()` refuses a partitioned table, a partition, an inheritance child and an inheritance parent (`feature_not_supported`); `ddl_sync()` refuses DDL that makes an audited table join a partition tree or an inheritance hierarchy (`ATTACH PARTITION`, `INHERIT`, `CREATE TABLE ... INHERITS`). Reason: pg_dump/pg_restore of an audited partition tree can lose rows (`pg_restore -j`) and an audited inheritance child can be restored without its triggers. The partition machinery below (per-member TRUNCATE triggers, `truncate_pending`, `sync_partition_triggers()`, descendant expansion in `ddl_sync()`) is dormant: unreachable while the refusal stands. The restore reproductions (tests 70/71, red) live on local branch `known-bugs/restore-partition-inherits`.
- **TRUNCATE**: every member of a monitored partition tree carries `pgaudix_truncate_trigger`: BEFORE on partitioned relations (root and intermediate), AFTER on leaves and plain tables. PostgreSQL fires all BEFORE statement triggers of a TRUNCATE before any AFTER one, so the topmost truncated relation runs first: it writes one `T` row and records in `pgaudix.truncate_pending` (pid, audit table, txid, count) how many triggers of the same statement follow; those consume the count instead of writing. Only descendants whose trigger will fire under the session's replication role are counted ('A', plus 'O' or 'R'). A direct TRUNCATE of a leaf, or a second TRUNCATE in the same transaction, finds no pending count and is recorded.
- **UPDATE filter**: `monitored_tables.ignore_columns name[]`. NULL (default): every UPDATE recorded. Otherwise the C trigger compares OLD and NEW on every written column not in the list (binary, after detoast, NULL-aware) and skips the U row when none changed; `'{}'` skips only no-op UPDATEs. The filter is read from the registry (matched by the trigger argument) when the plan cache entry is built, with the latest snapshot (a REPEATABLE READ transaction must not cache a superseded setting); a library newer than the installed SQL (no `ignore_columns` column) runs without filter. `set_ignore_columns()` invalidates the cached entries through `invalidate_plan_cache()` (relcache invalidation of the source); a cache entry is marked valid before it is built, so an invalidation that arrives mid-build (the registry read and the INSERT prepare take locks) is not lost. Column names are validated through `column_attnum()` (syscache), after locking the source `ACCESS SHARE`; `enable()` takes that lock after its registry lock. `ddl_sync()` keeps the list in step: renamed columns are renamed in it (all in one pass), dropped ones removed, and names that are not live source columns pruned; it re-reads the list `FOR UPDATE` (REPEATABLE READ gets a serialization error rather than a stale list); `drop_cleanup()` also removes columns reported dropped by `sql_drop` (`DROP TYPE ... CASCADE` drops columns with no ALTER TABLE event). `status()` does not show it (its OUT columns would need DROP FUNCTION, losing GRANTs).
- **status()** is a read-only SQL function (resolves stale OIDs by name without writing) so it works on a hot standby.
- **Recursion guard**: `pgaudix.ddl_guard` table (one row per backend pid while `ddl_sync()`/`enable()` run their own DDL). Not a GUC, so it cannot be set by users. `drop_cleanup()` also returns early while the guard is held (the DROP TRIGGER / DROP COLUMN issued by our own DDL).
- **C plan cache**: one saved SPI plan per source relation, invalidated by a relcache callback; stale entries (including dropped partitions) are freed on the next trigger call unless the plan is executing (`in_use`); a nested trigger call that finds its entry stale and in use prepares a private, uncached plan for that call.
- **Security**: All functions are SECURITY DEFINER with `SET search_path = pgaudix, pg_catalog, pg_temp` and `REVOKE EXECUTE FROM PUBLIC`; `enable()`/`disable()` check table ownership via `pgaudix.invoker()` (the `role` GUC, else `session_user`). C trigger validates tgargs format. Audit tables are write-protected (REVOKE from PUBLIC). Concurrent enable() calls are serialized. Event and DML triggers are ENABLE ALWAYS.

## Key Files

- `src/pgaudix.c` — C DML trigger function using SPI
- `pgaudix--1.2.2.sql` — full SQL install script for fresh installs (current version)
- `pgaudix--1.2.1--1.2.2.sql`, `pgaudix--1.2.0--1.2.1.sql`, `pgaudix--1.1.0--1.2.0.sql` and `pgaudix--1.0.0--1.1.0.sql` — upgrade deltas (1.2.0 → 1.2.1 also drops the mirrors left live by the CASCADE bug); `pgaudix--1.2.1.sql`, `pgaudix--1.2.0.sql`, `pgaudix--1.1.0.sql` and `pgaudix--1.0.0.sql` are previous releases, kept as is
- Future versions: ship a full `pgaudix--X.Y.Z.sql` plus a `pgaudix--<previous>--X.Y.Z.sql` delta; never rewrite a released script in place. `test/sql/pgaudix_upgrade.sql` checks that the upgraded catalog matches a fresh install
- Releasing: no manual tag. Merging into `main` a change of `default_version` in `pgaudix.control` (with its scripts) makes `.github/workflows/release.yml` build and test the packages and the Docker image and then create the GitHub Release with tag `v<default_version>`; pushes that keep the version stop at its first job
- `Makefile` — PGXS build (`make USE_PGXS=1`)
- `pgaudix.control` — Extension metadata
- `docker/Dockerfile.release` — release image (`postgres:<major>` + installed extension) pushed to `ghcr.io/sipesistemas/pgaudix` by the release workflow; `docker/smoke-test.sh` checks `CREATE EXTENSION` against it. The root `Dockerfile` is the dev environment only

## API

- `pgaudix.enable(target_table regclass)` / `pgaudix.enable(target_table regclass, audit_schema name)` — Start auditing a table (creates `_audit` table + trigger); thin wrappers over the three-argument form, kept so GRANTs on the 1.0.0 / 1.1.0 signatures keep working
- `pgaudix.enable(target_table regclass, audit_schema name, ignore_columns name[])` — Same, with the audit table in `audit_schema` (NULL: the source's schema) and an UPDATE filter (NULL: none) (`monitored_tables.audit_schema_pinned`): it stays there when the source moves (SET SCHEMA, ALTER SCHEMA RENAME), and the registration follows when the audit table's own schema is renamed. Requires CREATE on that schema for non-superusers. The DDL-sync pre-pass handles both sources and audit tables touched by a command: an unpinned audit table is kept in its source's schema, a pinned one where it is, and both keep the name derived from the source
- `pgaudix.set_ignore_columns(target_table regclass, ignore_columns name[])` — Change the UPDATE filter of a monitored table (owner check, validation, cache invalidation)
- `pgaudix.disable(target_table regclass, drop_data bool DEFAULT false)` — Stop auditing
- `pgaudix.status()` — List all monitored tables with integrity flags
- Internal helpers (not for users): `heal_registry()`, `sync_partition_triggers()`, `audit_type()`, `check_table_owner()`, `invoker()`, `check_alignment(source, audit)` (raises when the audit table was restored out of alignment; used by `trigger_check()` and `ddl_sync()`), `rebuild_hint()` (the disable → rename → enable advice of the alignment errors; the `enable()` call carries the registration's pinned audit schema and ignore list, so following it registers the table as it was), `reserved_columns()` (single list of the metadata column names used by `enable()` and `ddl_sync()`), `audit_name()` (source name → audit name, rejects names that would truncate at 63 bytes; used by `enable()` and the RENAME pre-pass), `audit_tgarg()` (the force-quoted `"schema"."table"` DML trigger argument, used by `enable()`, the pre-pass and `is_source_of()`), `is_source_of(rel, audit_schema, audit_table)` (does `rel` carry our DML trigger naming that audit table; the single definition of "this relation is this registration's source"), `ignore_columns_of()` (validates and normalizes an ignore list), `invalidate_plan_cache()` (C; relcache invalidation of a source), `column_attnum()` (C; attnum of a live column via the syscache, so validation under REPEATABLE READ sees the current catalog)

## Conventions

- All code, comments, function names, and error messages in **English**
- Audit metadata columns prefixed with `audit_` (audit_id, audit_operation, audit_timestamp, audit_txid, audit_user, audit_client_addr, audit_app_name, audit_app_user, audit_app_user_ip); `audit_app_user_ip` is the last one and defines the attnum offset used by DDL sync. The list lives in `pgaudix.reserved_columns()`
- `audit_app_user` and `audit_app_user_ip` (both `text`) come from the `pgaudix.app_user` / `pgaudix.app_user_ip` GUCs that the application sets per transaction (`SET LOCAL`); NULL when unset (`NULLIF(..., '')`, because `current_setting(..., true)` returns `''` once the GUC was ever set in the session)
- Mirrored columns keep their original names
- Extension schema: `pgaudix`
- Version: 1.2.2 (upgrade path 1.0.0 -> 1.1.0 -> 1.2.0 -> 1.2.1 -> 1.2.2; none from the 0.x pre-releases)

## Development Environment

Docker-based (Windows host). PostgreSQL 18 runs inside a container with build tools.

- **Port**: 5433 (mapped from container's 5432)
- **Database**: `pgaudix_dev`
- **User**: `postgres`

## Build & Test

```bash
# Start everything (builds extension + starts PostgreSQL)
docker compose up --build -d

# Connect to database
docker compose exec pgaudix psql -U postgres -d pgaudix_dev

# Rebuild after code changes
docker compose exec pgaudix bash -c "cd /pgaudix && make USE_PGXS=1 install"

# Run regression tests
docker compose exec pgaudix bash -c "cd /pgaudix && make USE_PGXS=1 installcheck"
```

## Testing conventions

- Bug fixes are done TDD-style: add a numbered block to `test/sql/pgaudix_test.sql`, run `installcheck` to see it fail, fix, review `regression.diffs`, then promote `results/pgaudix_test.out` to `test/expected/`.
- Scenarios pg_regress cannot drive (real pg_dump/restore, other login roles) are verified ad hoc in the container and described in the test comments.
