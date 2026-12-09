# pgaudix

A native PostgreSQL extension for automatic table auditing. It mirrors table columns into audit tables and automatically keeps them in sync when the source table structure changes.

## Features

- **Automatic audit tables**: creates a `<table>_audit` table with all columns from the source table plus audit metadata
- **DML tracking**: captures every INSERT, UPDATE, DELETE, and TRUNCATE operation
- **Single-row audit**: one audit row per operation with current values (`I`, `U`, `D`, `T`)
- **UPDATE filter** (optional): skip UPDATEs that change nothing, or only columns you choose to ignore (`updated_at`, `updated_by`, ...)
- **DDL sync**: automatically propagates `ALTER TABLE` changes (add/drop/rename columns, type changes) to the audit table, including table renames
- **High performance**: the DML trigger is written in C using PostgreSQL's SPI interface
- **Write-protected audit tables**: audit tables are locked down — only the trigger can write to them

## Requirements

- PostgreSQL 18+
- Docker (for development)

## Quick Start

### 1. Start the development environment

```bash
docker compose up --build -d
```

This builds the extension inside a PostgreSQL 18 container and starts it on **port 5433**.

### 2. Connect to the database

```bash
docker compose exec pgaudix psql -U postgres -d pgaudix_dev
```

Or connect from any PostgreSQL client:

| Parameter | Value           |
|-----------|-----------------|
| Host      | `localhost`     |
| Port      | `5433`          |
| Database  | `pgaudix_dev`  |
| User      | `postgres`      |
| Password  | *(none)*        |

### 3. Enable the extension

```sql
CREATE EXTENSION pgaudix;
```

> The extension must be created once per database. To make it available in every new database, install it in `template1`.

## Docker image

Every release publishes the official `postgres` image (Debian) with pgaudix installed, for `linux/amd64` and `linux/arm64`:

| Tag                        | Points to                                |
|----------------------------|------------------------------------------|
| `ghcr.io/sipesistemas/pgaudix:<version>-pg<major>` | that release, e.g. `1.2.2-pg18` |
| `ghcr.io/sipesistemas/pgaudix:pg<major>`           | the latest release for that major |

Majors: 18 and 19. The image behaves exactly like `postgres:<major>` (same environment variables, entrypoint and data directory); the extension is installed but not created, so run `CREATE EXTENSION pgaudix;` in each database (or in `template1`, or from a script in `/docker-entrypoint-initdb.d/`).

```bash
docker run -d -p 5432:5432 -e POSTGRES_PASSWORD=postgres ghcr.io/sipesistemas/pgaudix:1.2.2-pg18
```

docker-compose:

```yaml
services:
  db:
    image: ghcr.io/sipesistemas/pgaudix:1.2.2-pg18
    environment:
      POSTGRES_PASSWORD: postgres
    ports:
      - "5432:5432"
```

Testcontainers (.NET, `Testcontainers.PostgreSql`):

```csharp
var postgres = new PostgreSqlBuilder()
    .WithImage("ghcr.io/sipesistemas/pgaudix:1.2.2-pg18")
    .Build();
```

Pin `<version>-pg<major>` in CI and tests; `pg<major>` moves with every release. To build the image locally from a checkout:

```bash
docker build -f docker/Dockerfile.release --build-arg PG_MAJOR=18 -t pgaudix:pg18 .
docker/smoke-test.sh pgaudix:pg18   # CREATE EXTENSION + version check
```

## Usage

### Enable auditing on a table

```sql
CREATE TABLE orders (
    id      serial PRIMARY KEY,
    amount  numeric(10,2),
    status  text
);

SELECT pgaudix.enable('orders');
```

This creates `orders_audit` in the same schema with:

| Column              | Type                     | Description                     |
|---------------------|--------------------------|---------------------------------|
| `audit_id`          | `bigserial`              | Unique audit row identifier     |
| `audit_operation`   | `char(1)`                | `I`, `U`, `D`, or `T`          |
| `audit_timestamp`   | `timestamptz`            | When the operation happened     |
| `audit_txid`        | `bigint`                 | Transaction ID                  |
| `audit_user`        | `name`                   | User who performed the action   |
| `audit_client_addr` | `inet`                   | Client IP address               |
| `audit_app_name`    | `text`                   | Application name                |
| `audit_app_user`    | `text`                   | Application user, see below     |
| `audit_app_user_ip` | `text`                   | Application user's IP, see below |
| `id`                | `integer`                | *(mirrored from source)*        |
| `amount`            | `numeric(10,2)`          | *(mirrored from source)*        |
| `status`            | `text`                   | *(mirrored from source)*        |

### Keeping audit tables in a schema of their own

By default the audit table sits next to its source. Pass `audit_schema` to create it in another schema instead, for example to keep every log in one place, apart from the application's tables:

```sql
CREATE SCHEMA audit;
SELECT pgaudix.enable('orders', audit_schema := 'audit');
-- creates audit.orders_audit
```

The schema must exist, and a caller that is not a superuser needs `CREATE` on it. The audit table then stays in that schema: `ALTER TABLE orders SET SCHEMA ...` and renaming the source's schema move only the source, while `ALTER SCHEMA audit RENAME ...` is followed by the registration. Renaming the source still renames its audit table. Two sources with the same table name cannot share one audit schema (the second `enable()`, or a `RENAME` onto that name, is refused).

### Skipping UPDATEs that change nothing that matters

By default every UPDATE is recorded, even one that writes back the same values. ORMs often save whole entities (every column, every time) and bump an `updated_at` / `updated_by` column on each save, so most of those audit rows carry no information. The UPDATE filter drops them:

```sql
-- At enable time (positional, or with named arguments)
SELECT pgaudix.enable('orders', NULL, '{updated_at, updated_by}');
SELECT pgaudix.enable(target_table => 'orders', audit_schema => NULL,
                      ignore_columns => '{updated_at, updated_by}');

-- Or later, on a table already audited (no disable/enable needed)
SELECT pgaudix.set_ignore_columns('orders', '{updated_at, updated_by}');
```

`ignore_columns` has three kinds of values:

| `ignore_columns` | UPDATE recorded when |
|------------------|----------------------|
| `NULL` (default) | always (every UPDATE, as in 1.1.0) |
| `'{}'`           | at least one column changed |
| `'{a, b}'`       | at least one column other than `a` and `b` changed |

How it behaves:

- OLD and NEW are compared column by column, **byte for byte** (after detoasting, so a value stored compressed or out of line compares by content). `NULL` → value and value → `NULL` are changes; `NULL` → `NULL` is not (`IS DISTINCT FROM` semantics). The comparison is binary on purpose: an audit log must not lose a change the type's `=` would call equal (`'A' = 'a'` in `citext`, `1.0 = 1.00` in `numeric`), and some types have no `=` at all (`json`, `point`). The flip side: a value that only changes its representation (`numeric` scale, `json` whitespace) is recorded; `jsonb` normalizes its input, so it is not.
- Only UPDATE is filtered. INSERT, DELETE and TRUNCATE are always recorded.
- A recorded UPDATE still stores the whole row, ignored columns included (with their current value). Skipped UPDATEs leave no trace, so the "before" values of an ignored column are no longer the previous audit row.
- Virtual generated columns (PostgreSQL 18+) are never compared (they have no stored value, and their audit column is always `NULL`); stored generated columns are.
- Columns are kept by name and follow DDL: `RENAME COLUMN` keeps an ignored column ignored under its new name; `DROP COLUMN` removes it from the list (a column added later with the same name is compared). Dropping the last ignored column leaves `'{}'`: no-op UPDATEs stay filtered; pass `NULL` to turn the filter off.
- Each name must be an existing column of the table (duplicates are removed, the list is kept in column order). Changing the filter requires owning the table, like `enable()`.
- `set_ignore_columns()` takes effect at once in its own session and, when its transaction commits, in every other session (each backend caches the filter with its audit plan and is told to rebuild it; a transaction already running there picks it up by its next transaction at the latest). A rollback undoes it.
- The filter is stored in the registry (`pgaudix.monitored_tables.ignore_columns`) and survives `pg_dump` / restore. `status()` does not show it (its result columns are unchanged since 1.1.0); query the registry instead: `SELECT source_schema, source_table, ignore_columns FROM pgaudix.monitored_tables` (a role other than a superuser needs `SELECT` on it, see *Privileges*).

Cost: comparing a row that turns out to be changed adds about 0.1–0.2 µs to the ~8 µs an audited UPDATE costs; a skipped UPDATE costs about 0.5 µs instead of the full audit INSERT (see *Benchmark*).

### Identifying the application user

`audit_user` is the PostgreSQL role of the connection and `audit_client_addr` is the address it came from. An application that connects with a single role (the usual SaaS setup) records that role and its own server address on every row, so it also reports the end user, and the end user's address, through session variables, once per transaction or request:

```sql
BEGIN;
SET LOCAL pgaudix.app_user = 'user-4711';       -- or: SELECT set_config('pgaudix.app_user', 'user-4711', true);
SET LOCAL pgaudix.app_user_ip = '203.0.113.7';  -- optional
UPDATE orders SET status = 'shipped' WHERE id = 1;
COMMIT;
```

The audit row stores them in `audit_app_user` and `audit_app_user_ip`; each is NULL when nothing was set (an empty string counts as unset, since PostgreSQL reports a custom setting as `''` once the session has ever set it). `SET LOCAL` ends with the transaction, so connection pools are safe. Both are free text: the values are whatever the application declares (the IP may be a proxy list such as `203.0.113.7, 10.0.0.2`), so trust them as much as you trust the application; `audit_user` and `audit_client_addr` remain the authenticated identity and connection address.

### How operations are recorded

**INSERT** — one audit row:

```sql
INSERT INTO orders (amount, status) VALUES (100.50, 'pending');

SELECT audit_operation, id, amount, status FROM orders_audit;
--  audit_operation | id | amount | status
-- ----------------+----+--------+---------
--  I               |  1 | 100.50 | pending
```

**UPDATE** — one audit row with the new values:

```sql
UPDATE orders SET status = 'shipped', amount = 105.00 WHERE id = 1;

SELECT audit_operation, id, amount, status FROM orders_audit ORDER BY audit_id;
--  audit_operation | id | amount | status
-- ----------------+----+--------+---------
--  I               |  1 | 100.50 | pending
--  U               |  1 | 105.00 | shipped
```

> The "before" values of any UPDATE are the previous audit row for that record — no need to store them twice. With an UPDATE filter (see *Skipping UPDATEs that change nothing that matters*) this holds for the compared columns only.

**DELETE** — one audit row with the deleted values:

```sql
DELETE FROM orders WHERE id = 1;

SELECT audit_operation, id, amount, status FROM orders_audit ORDER BY audit_id;
--  audit_operation | id | amount | status
-- ----------------+----+--------+---------
--  I               |  1 | 100.50 | pending
--  U               |  1 | 105.00 | shipped
--  D               |  1 | 105.00 | shipped
```

**TRUNCATE** — one audit row with NULL data columns:

```sql
TRUNCATE orders;

SELECT audit_operation, id, amount, status FROM orders_audit ORDER BY audit_id;
--  audit_operation | id | amount | status
-- ----------------+----+--------+---------
--  ...previous rows...
--  T               |    |        |
```

> TRUNCATE cannot capture individual row values (PostgreSQL limitation), but pgaudix records that a TRUNCATE happened.

### Automatic DDL sync

When you alter the source table, the audit table is updated automatically:

```sql
-- Add a column
ALTER TABLE orders ADD COLUMN notes text;
-- orders_audit now also has a "notes" column

-- Rename a column
ALTER TABLE orders RENAME COLUMN notes TO description;
-- orders_audit column is renamed too

-- Change a column type
ALTER TABLE orders ALTER COLUMN amount TYPE numeric(12,4);
-- orders_audit column type is updated too

-- Drop a column
ALTER TABLE orders DROP COLUMN description;
-- orders_audit column is dropped too (its audit history goes with it)

-- Rename the table
ALTER TABLE orders RENAME TO orders_v2;
-- orders_audit is renamed to orders_v2_audit, triggers updated automatically
```

Details worth knowing:

- **Type changes** are applied to the audit table with an explicit cast (`USING column::newtype`). If the audit history cannot be converted (for example `int` to `uuid`), the audit column is converted to `text` instead and a `WARNING` is raised: history is preserved and auditing keeps working. An audit column of type `text` is never changed again. **Narrowing a character type truncates history**: an explicit cast to `varchar(n)` / `char(n)` cuts longer values instead of failing, so `varchar(20)` → `varchar(5)` turns an audited `'Alexander'` into `'Alexa'` without a warning, even though the source's own `ALTER` only succeeds once its current values fit.
- **Domains** are mirrored with their base type (`numeric(8,2)` for a domain over it), so `NOT NULL` or `CHECK` constraints of the domain do not reject the NULL data of `T` rows.
- **Every `TRUNCATE` is recorded**, also when several run inside one function or `DO` block.
- **UPDATE filter**: an ignored column that is renamed stays ignored under its new name; one that is dropped leaves `ignore_columns`, also when it goes away without an `ALTER TABLE` (`DROP TYPE ... CASCADE`).
- **Typed tables** (`CREATE TABLE ... OF type`): `ALTER TYPE ... ADD / DROP / RENAME / ALTER ATTRIBUTE ... CASCADE` is synced like the equivalent `ALTER TABLE`.
- **Other command tags**: `ALTER VIEW`, `ALTER FOREIGN TABLE` and `ALTER MATERIALIZED VIEW ... RENAME COLUMN`, and `ALTER INDEX ... RENAME TO`, also work on a plain table and are synced too.
- **Generated columns**: stored generated columns are mirrored with their values. Virtual generated columns (PostgreSQL 18+) have no stored value, so their audit column is always `NULL`; derive the value from the audited columns when needed.
- **`session_replication_role = replica`**: DML, TRUNCATE and DDL sync keep working (all triggers are `ENABLE ALWAYS`).

### Check monitored tables

```sql
SELECT source_table, audit_table, audit_table_exists, dml_trigger_enabled, truncate_trigger_enabled
FROM pgaudix.status();
--  source_table | audit_table  | audit_table_exists | dml_trigger_enabled | truncate_trigger_enabled
-- --------------+--------------+--------------------+---------------------+--------------------------
--  orders       | orders_audit | t                  | t                   | t
```

`status()` returns one row per monitored table with `source_schema`, `source_table`, `audit_schema`, `audit_table`, `created_at`, plus integrity checks: `audit_table_exists`, `dml_trigger_exists`, `dml_trigger_enabled`, `truncate_trigger_exists` and `truncate_trigger_enabled`. A `false` in any of the last five means someone changed the audit objects behind pgaudix's back. `status()` is read-only, so it also works on a hot standby and inside a read-only transaction.

### Disable auditing

```sql
-- Stop auditing but keep the audit data
SELECT pgaudix.disable('orders');

-- Stop auditing and drop the audit table
SELECT pgaudix.disable('orders', drop_data := true);
```

## API Reference

| Function | Description |
|----------|-------------|
| `pgaudix.enable(target_table regclass)` | Start auditing a table. Creates the `_audit` table in the source's schema, and triggers. Caller must own the table or be a superuser. Regular tables only: partitioned tables, partitions and tables that use inheritance are refused (see *Not supported*). |
| `pgaudix.enable(target_table regclass, audit_schema name)` | Same, with the audit table created in `audit_schema`, where it stays (see *Keeping audit tables in a schema of their own*). `NULL` behaves like the one-argument form. The caller also needs `CREATE` on `audit_schema`. |
| `pgaudix.enable(target_table regclass, audit_schema name, ignore_columns name[])` | Same, with an UPDATE filter (see *Skipping UPDATEs that change nothing that matters*). `NULL` records every UPDATE. |
| `pgaudix.set_ignore_columns(target_table regclass, ignore_columns name[])` | Change the UPDATE filter of a monitored table. Same ownership rule. |
| `pgaudix.disable(target_table regclass, drop_data boolean DEFAULT false)` | Stop auditing. Optionally drops the audit table. Same ownership rule. |
| `pgaudix.status()` | List all monitored tables with integrity checks. |

### Privileges

`CREATE EXTENSION pgaudix` requires a superuser. None of the functions is executable by `PUBLIC`. To let a role manage auditing of the tables it owns:

```sql
GRANT USAGE ON SCHEMA pgaudix TO app_admin;
GRANT EXECUTE ON FUNCTION pgaudix.enable(regclass),
                          pgaudix.enable(regclass, name),
                          pgaudix.enable(regclass, name, name[]),
                          pgaudix.set_ignore_columns(regclass, name[]),
                          pgaudix.disable(regclass, boolean),
                          pgaudix.status() TO app_admin;
-- Optional: read the registry (to see each table's UPDATE filter)
GRANT SELECT ON pgaudix.monitored_tables TO app_admin;
```

Audit tables are owned by the extension owner. Grant `SELECT` on `<table>_audit` explicitly to whoever needs to read the log.

### Upgrading

Install the new release files and run, in each database that has the extension:

```sql
ALTER EXTENSION pgaudix UPDATE TO '1.2.2';
```

From 1.0.0 or 1.1.0 the update runs through the versions in between automatically. Install the new shared library before running it (the 1.2.x SQL needs it; the new library also keeps working with the older SQL until the update runs, with no UPDATE filter).

There is no downgrade: a dump taken from a 1.2.0 database restores only into a server with pgaudix 1.2.0 or later (restoring it into 1.1.0 fails on the `ignore_columns` column of the registry, and `psql` would carry on without the registrations).

- **1.2.1 → 1.2.2**: bug fix, same API and registry. The errors that ask for an audit table to be rebuilt (see *Backup and restore* and *Limitations*) gave `pgaudix.enable()` only the table: followed as written, they put the new audit table next to its source, even when it was kept in an audit schema of its own, and dropped the UPDATE filter. They now give the `enable()` call that registers the table as it was, for example `pgaudix.enable('public.orders', 'audit', '{updated_at}')`.
- **1.2.0 → 1.2.1**: bug fixes, same API and registry. A source column dropped by `DROP DOMAIN` / `DROP COLLATION` / `DROP FUNCTION ... CASCADE` (a domain column, a column with that collation, a generated column using that function) used to leave its mirror in the audit table; the update drops those mirrors, with their history, as any later DDL on the table would have (a `WARNING` names each one). `pg_restore -j` no longer deadlocks. A new event trigger, `pgaudix_trigger_check` (on `CREATE TRIGGER`), guards restores of dumps taken with older versions: see *Backup and restore*.
- **1.1.0 → 1.2.0**: existing registrations get `ignore_columns = NULL`, so they keep recording every UPDATE. GRANTs on `enable(regclass)` and `enable(regclass, name)` are kept; `enable(regclass, name, name[])` and `set_ignore_columns(regclass, name[])` are new, so grant them separately.
- **1.0.0 → 1.1.0**: existing registrations keep their audit tables next to their sources, and GRANTs on `enable(regclass)` are kept. `enable(regclass, name)` is new, so grant it separately.

### Backup and restore

The registry is dumped by `pg_dump` together with the audit tables and triggers. After a restore, pgaudix re-resolves the tables by name on first use (also when an old OID was reused by an unrelated table in the new cluster), so `status()`, `disable()` and DDL sync keep working without manual steps. A registration whose source table was not restored is kept as an orphan (`status()` shows it without a DML trigger); `pgaudix.disable('schema.table', drop_data := true)` removes it, and is required before a new table of that name can be enabled or a monitored table renamed to it. Its audit table is never removed on its own: dropping an unrelated table that carries the orphan's name leaves it alone, because only a table that carries the pgaudix DML trigger for that audit table is treated as its source. For the same reason a source that lost its trigger (a restore without the extension's shared library) and is then dropped leaves its registration and audit table behind for `disable()`.

Dumps taken with pgaudix 1.2.0 or older: if a column of an audited table was dropped by `DROP DOMAIN` / `DROP COLLATION` / `DROP FUNCTION ... CASCADE` and the table saw no DDL between that and the dump, its audit table was dumped with the dropped column's mirror, and restores with its columns out of line with the source's. Before 1.2.1 the restore then mixed up the history of the columns after it. Now the restore of that table's DML trigger fails with an error that names the table (the rest of the restore goes on, unless it stops at the first error or runs as a single transaction; a plain-text dump run by `psql` also reports that the trigger does not exist when it enables it), leaving the table unaudited and its audit table as dumped: DDL on the table no longer touches it. Rebuild it as the error says: `pgaudix.disable('schema.table')` (the audit table is kept), rename the audit table to keep its history, then run the `pgaudix.enable()` call the error gives, which keeps the table's audit schema and UPDATE filter. Updating the database to 1.2.1 or later before taking the dump avoids it.

## Development

### Rebuild after code changes

```bash
docker compose exec pgaudix bash -c "cd /pgaudix && make USE_PGXS=1 install"
```

Then reconnect or reload the extension:

```sql
-- In a new psql session, the updated .so is loaded automatically
```

### Run regression tests

```bash
docker compose exec pgaudix bash -c "cd /pgaudix && make USE_PGXS=1 installcheck"
```

### Benchmark

`make USE_PGXS=1 bench` runs `test/bench.sql`: 200k-row INSERT, UPDATE and DELETE on a 6-column table without auditing (*plain*), audited (*audited*) and audited with `ignore_columns => '{e}'` (*filtered*), best of three rounds. `UPDATE` changes a compared column (every row is compared, then recorded: the comparison is pure overhead); `UPDATE (e)` changes only the ignored column (every row is compared and skipped). It is a measurement, not a CI test: numbers depend on the machine, so compare runs on the same host. Reference on a developer workstation (PostgreSQL 17 in Docker):

| Operation    | Plain | Audited | Filtered | Audit cost per row | Filtered cost per row |
|--------------|------:|--------:|---------:|-------------------:|----------------------:|
| INSERT       | 128 ms | 1768 ms | 1770 ms |             8.2 µs |                8.2 µs |
| UPDATE       | 178 ms | 1871 ms | 1895 ms |             8.5 µs |                8.6 µs |
| UPDATE (e)   | 202 ms | 1862 ms |  297 ms |             8.3 µs |                0.5 µs |
| DELETE       |  70 ms | 1725 ms | 1722 ms |             8.3 µs |                8.3 µs |

The remaining cost is the INSERT into the audit table (primary key and timestamp index); the trigger caches its plan (and UPDATE filter) per relation.

### Project structure

```
pgaudix/
├── Dockerfile                  # Build environment (postgres:18 + build tools)
├── docker-compose.yml          # Dev environment on port 5433
├── docker/
│   ├── Dockerfile.release      # Release image (postgres:<major> + pgaudix), published to ghcr.io
│   └── smoke-test.sh           # CREATE EXTENSION check against an image
├── Makefile                    # PGXS build system
├── pgaudix.control            # Extension metadata
├── pgaudix--1.2.2.sql         # SQL install script (PL/pgSQL functions, event triggers)
├── pgaudix--1.2.1--1.2.2.sql  # Upgrade script from 1.2.1
├── pgaudix--1.2.0--1.2.1.sql  # Upgrade script from 1.2.0
├── pgaudix--1.1.0--1.2.0.sql  # Upgrade script from 1.1.0
├── pgaudix--1.0.0--1.1.0.sql  # Upgrade script from 1.0.0
├── pgaudix--1.2.1.sql         # Install scripts of previous releases (kept, never edited)
├── pgaudix--1.2.0.sql
├── pgaudix--1.1.0.sql
├── pgaudix--1.0.0.sql
├── install.sh / install.bat   # Install a release build (Linux, Windows)
├── src/
│   ├── pgaudix.h              # Constants and declarations
│   └── pgaudix.c              # C trigger function (SPI-based DML auditing)
├── test/
│   ├── bench.sql                   # Benchmark (make bench)
│   ├── sql/
│   │   ├── pgaudix_test.sql        # Regression test input
│   │   ├── pgaudix_upgrade.sql     # ALTER EXTENSION UPDATE 1.0.0 -> 1.1.0 -> 1.2.0 -> 1.2.1 -> 1.2.2
│   │   └── pgaudix_generated.sql   # PostgreSQL 18+ only (virtual generated columns)
│   └── expected/
│       ├── pgaudix_test.out
│       ├── pgaudix_upgrade.out
│       └── pgaudix_generated.out
└── .github/workflows/          # CI (tests on PG 18/19) and release builds
```

## Security

- All functions use `SECURITY DEFINER` with `SET search_path = pgaudix, pg_catalog, pg_temp` (`pg_temp` last, so temporary objects cannot shadow types or functions)
- No function is executable by `PUBLIC`; `enable()` and `disable()` also require the caller to own the target table (see *Privileges*)
- `enable()` with `audit_schema` also requires `CREATE` on that schema: the audit table is created by the extension owner, so without this check a table owner could place its log in any schema
- The trigger functions cannot be attached to other tables by non-superusers, so audit rows cannot be forged
- The C trigger function validates its arguments against injection attacks
- Audit tables are protected: `INSERT`, `UPDATE`, `DELETE` and `TRUNCATE` are revoked from `PUBLIC` — only the trigger (running as `SECURITY DEFINER`) can write audit rows
- The DDL-sync recursion guard is a table in the `pgaudix` schema, not a settable parameter, so it cannot be used to switch the sync off
- The `audit_user` column captures `session_user` (the authenticated identity) rather than `current_user`, so it cannot be spoofed via `SET ROLE`
- Concurrent `enable()` calls are serialized with an explicit lock to prevent race conditions
- The `enable()` function rejects duplicate registrations
- Direct `ALTER TABLE` on audit tables produces a warning. A column added and dropped, or a mirrored column dropped, directly on the audit table leaves a dropped slot that a later source column cannot take (attnums are never recycled); the `ALTER TABLE` that adds such a column is refused with a message explaining how to rebuild the audit table (`disable()`, rename the audit table to keep its history, then the `enable()` call the message gives)

## Not supported: partitioned tables and table inheritance

pgaudix audits **regular tables only**. It does not support:

- **Partitioned tables** (`PARTITION BY`) and their **partitions**
- **Table inheritance** (`INHERITS`): neither the parent nor the child tables

`enable()` refuses these tables with an error (SQLSTATE `0A000`, `feature_not_supported`) and creates nothing:

```sql
SELECT pgaudix.enable('measurements');
-- ERROR:  pgaudix: cannot audit public.measurements: partitioned tables are not supported
SELECT pgaudix.enable('measurements_2026_01');
-- ERROR:  pgaudix: cannot audit public.measurements_2026_01: it is a partition of public.measurements; partitioned tables are not supported
SELECT pgaudix.enable('customer');
-- ERROR:  pgaudix: cannot audit public.customer: it inherits from public.person; table inheritance (INHERITS) is not supported
```

An audited table cannot join one later either: `ALTER TABLE ... ATTACH PARTITION`, `ALTER TABLE ... INHERIT` and `CREATE TABLE ... INHERITS` involving an audited table are refused. Run `pgaudix.disable()` on it first.

Why: a logical backup/restore (`pg_dump` / `pg_restore`) of such tables is not safe with pgaudix. A parallel `pg_restore -j` of an audited partition tree can lose the rows of a partition, `pg_restore -1` aborts, and an audited inheritance child can come back without its triggers (unaudited). Regular tables restore correctly with `pg_restore` (serial or `-j`) and with `psql`.

## Known Limitations

- TRUNCATE is audited at the statement level (operation `T`) but individual row values cannot be captured (PostgreSQL limitation)
- Source columns starting with `audit_` will work but may cause confusion when reading the audit table; the nine metadata names themselves (see `pgaudix.reserved_columns()`) are rejected
- The audit table reserves one column slot per source attnum (dropped columns included) plus 9 metadata columns, so the source's highest attnum must be at most 1591 (PostgreSQL limit is 1600)
- Dropping a source column drops the mirrored column and its history (also when the column goes with a `DROP DOMAIN` / `COLLATION` / `FUNCTION ... CASCADE`); dropping a source table drops its audit table (use `disable()` first to keep the data)
- Partitioned tables and table inheritance are not supported (see above)
- `audit_user` is `session_user`; actions performed after `SET ROLE` are attributed to the login role (use `audit_app_user` to identify the acting user)
- The Windows build is compiled with MSYS2/mingw and tested against the MSYS2 PostgreSQL; loading it into an EDB (MSVC) installation has not been verified
- There is no automatic retention: audit tables grow until a superuser deletes old rows (`DELETE FROM orders_audit WHERE audit_timestamp < ...`). An audit table renamed by hand gets its registered name back, and one that follows its source is moved back to the source's schema (the DML trigger writes to the registered name); an audit table kept in its own schema may be moved to another schema, and the registration follows

## License

MIT
