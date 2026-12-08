#include "pgaudix.h"

#include "access/detoast.h"
#include "access/htup_details.h"
#include "catalog/namespace.h"
#include "catalog/pg_type.h"
#include "commands/trigger.h"
#include "executor/spi.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/datum.h"
#include "utils/hsearch.h"
#include "utils/inval.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"
#if PG_VERSION_NUM >= 160000
#include "varatt.h"
#endif

PG_MODULE_MAGIC;

PG_FUNCTION_INFO_V1(pgaudix_trigger);
PG_FUNCTION_INFO_V1(pgaudix_invalidate_plan_cache);
PG_FUNCTION_INFO_V1(pgaudix_column_attnum);

/*
 * Per-backend cache of prepared audit INSERT statements, one per source
 * relation (for a partitioned table: one per partition, since each partition
 * has its own tuple descriptor).
 *
 * Without it every audited row pays a full parse/analyze/plan of the INSERT,
 * which costs more than the INSERT itself. The plan is built from the source
 * tuple descriptor and the trigger argument (the audit table name), both of
 * which only change through DDL on the source relation, and any such DDL
 * invalidates the source's relcache entry in every backend. A relcache
 * callback therefore marks the entry stale; it is rebuilt on next use. Stale
 * plans are freed on the next trigger call, not inside the callback (which
 * may run during abort processing) and never while the plan is executing
 * (in_use, for a nested audit trigger fired from within the audit INSERT;
 * such a nested call that finds its entry stale prepares a private,
 * uncached plan instead). Entries of relations that were dropped are swept
 * the same way, so a
 * long-lived connection that churns through partitions does not accumulate
 * plans. Changes to the audit table itself are tracked by PostgreSQL's own
 * plan cache, which replans the saved statement.
 *
 * The entry also caches the UPDATE filter of the registration
 * (monitored_tables.ignore_columns): it is read when the plan is built, and
 * set_ignore_columns() sends a relcache invalidation of the source so every
 * backend rebuilds the entry, and reads the new setting, on its next call.
 */
typedef struct AuditPlanEntry
{
	Oid			relid;			/* hash key: source relation OID */
	bool		valid;			/* false once relid was invalidated */
	SPIPlanPtr	plan;			/* saved plan (SPI_keepplan), or NULL */
	int			nparams;		/* 1 (operation) + audited columns */
	int			natts;			/* natts of the tupdesc the plan was built for */
	int			in_use;			/* nesting depth of SPI_execute_plan on plan */
	bool		filter_updates; /* ignore_columns set: skip UPDATEs that change
								 * no compared column */
	int			ncompare;		/* number of compared columns */
	AttrNumber *compare;		/* their attnums (NULL when the filter is off) */
} AuditPlanEntry;

static HTAB *audit_plan_cache = NULL;

/*
 * Set when an entry may need sweeping: marked stale by the callback, or
 * created and not (yet) built (SPI_prepare may have failed after HASH_ENTER).
 */
static bool sweep_needed = false;

/*
 * Columns the trigger does not write: dropped columns, and virtual generated
 * columns (PostgreSQL 18+), which carry no stored value. enable()/ddl_sync()
 * still mirror a virtual column in the audit table (it stays NULL) so the
 * attnum alignment survives pg_dump/restore.
 */
static inline bool
skip_attribute(Form_pg_attribute attr)
{
	if (attr->attisdropped)
		return true;
#ifdef ATTRIBUTE_GENERATED_VIRTUAL
	if (attr->attgenerated == ATTRIBUTE_GENERATED_VIRTUAL)
		return true;
#endif
	return false;
}

/*
 * Relcache invalidation callback: mark the entry for relid stale, or all
 * entries when relid is InvalidOid (full cache reset).
 */
static void
audit_plan_cache_callback(Datum arg, Oid relid)
{
	AuditPlanEntry *entry;

	if (audit_plan_cache == NULL)
		return;

	if (OidIsValid(relid))
	{
		entry = (AuditPlanEntry *) hash_search(audit_plan_cache, &relid,
											   HASH_FIND, NULL);
		if (entry != NULL)
		{
			entry->valid = false;
			sweep_needed = true;
		}
	}
	else
	{
		HASH_SEQ_STATUS status;

		hash_seq_init(&status, audit_plan_cache);
		while ((entry = (AuditPlanEntry *) hash_seq_search(&status)) != NULL)
			entry->valid = false;
		sweep_needed = true;
	}
}

/*
 * Free and remove every stale entry that is not executing right now, except
 * the one for keep_relid (its caller rebuilds it in place). Safe to call only
 * from the trigger, never from the invalidation callback.
 */
static void
sweep_stale_plans(Oid keep_relid)
{
	HASH_SEQ_STATUS status;
	AuditPlanEntry *entry;
	int			remaining = 0;

	hash_seq_init(&status, audit_plan_cache);
	while ((entry = (AuditPlanEntry *) hash_seq_search(&status)) != NULL)
	{
		if (entry->valid)
			continue;
		if (entry->in_use > 0 || entry->relid == keep_relid)
		{
			remaining++;
			continue;
		}
		if (entry->plan != NULL)
			SPI_freeplan(entry->plan);
		if (entry->compare != NULL)
			pfree(entry->compare);
		/* dynahash allows removing the entry just returned by the scan */
		hash_search(audit_plan_cache, &entry->relid, HASH_REMOVE, NULL);
	}
	/* entries still in use (or the caller's) are swept on a later call */
	sweep_needed = (remaining > 0);
}

void
_PG_init(void)
{
	HASHCTL		ctl;

	memset(&ctl, 0, sizeof(ctl));
	ctl.keysize = sizeof(Oid);
	ctl.entrysize = sizeof(AuditPlanEntry);
	ctl.hcxt = TopMemoryContext;
	audit_plan_cache = hash_create("pgaudix audit plan cache", 16, &ctl,
								   HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

	CacheRegisterRelcacheCallback(audit_plan_cache_callback, (Datum) 0);
}

/*
 * Read the UPDATE filter of the registration whose audit table is
 * audit_table (the trigger argument) and record in entry which columns an
 * UPDATE is compared on: every written column (see skip_attribute()) that is
 * not listed in monitored_tables.ignore_columns. A NULL ignore_columns, or
 * no registration at all, leaves the filter off: every UPDATE is recorded.
 *
 * The registry is read with the latest snapshot, not the transaction's: the
 * result is cached across transactions, and a REPEATABLE READ transaction
 * that rebuilds the entry after a set_ignore_columns() committed must not
 * cache the setting its own snapshot still sees.
 *
 * compare is allocated in cxt. Must be called with SPI connected.
 */
static void
load_update_filter(AuditPlanEntry *entry, Oid relid, TupleDesc tupdesc,
				   const char *audit_table, MemoryContext cxt)
{
	Oid			nspid;
	Oid			regrelid;
	SPIPlanPtr	plan;
	Oid			argtypes[2] = {TEXTOID, OIDOID};
	Datum		values[2];
	Datum		value;
	bool		isnull;
	ArrayType  *arr;
	Datum	   *names;
	bool	   *elemnulls;
	int			nnames;
	int			ret;
	int			i;
	int			k;

	entry->filter_updates = false;
	entry->ncompare = 0;
	entry->compare = NULL;

	/*
	 * The library can be newer than the installed SQL objects (binaries
	 * upgraded, ALTER EXTENSION UPDATE not run yet): without the column there
	 * is no filter.
	 */
	nspid = get_namespace_oid("pgaudix", true);
	regrelid = OidIsValid(nspid) ? get_relname_relid("monitored_tables", nspid) : InvalidOid;
	if (!OidIsValid(regrelid) ||
		get_attnum(regrelid, "ignore_columns") == InvalidAttrNumber)
		return;

	/*
	 * Nothing makes the audit table name unique in the registry: an orphan
	 * row (source lost on a restore) may share it with a live one. Prefer
	 * the row registered under this relation's OID, then the one registered
	 * under its current name (OIDs are stale right after a restore).
	 */
	plan = SPI_prepare("SELECT mt.ignore_columns FROM pgaudix.monitored_tables mt"
					   " WHERE pgaudix.audit_tgarg(mt.audit_schema, mt.audit_table) = $1"
					   " ORDER BY mt.source_oid IS NOT DISTINCT FROM $2 DESC,"
					   "  EXISTS (SELECT 1 FROM pg_catalog.pg_class c"
					   "          JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace"
					   "          WHERE c.oid = $2 AND n.nspname = mt.source_schema"
					   "            AND c.relname = mt.source_table) DESC,"
					   "  mt.id"
					   " LIMIT 1",
					   2, argtypes);
	if (plan == NULL)
		elog(ERROR, "pgaudix: SPI_prepare failed: %s",
			 SPI_result_code_string(SPI_result));

	values[0] = CStringGetTextDatum(audit_table);
	values[1] = ObjectIdGetDatum(relid);
	ret = SPI_execute_snapshot(plan, values, NULL, GetLatestSnapshot(),
							   InvalidSnapshot, true, false, 1);
	if (ret != SPI_OK_SELECT)
		elog(ERROR, "pgaudix: registry lookup failed (SPI returned %d)", ret);

	if (SPI_processed == 0)
	{
		SPI_freetuptable(SPI_tuptable);
		SPI_freeplan(plan);
		return;
	}

	value = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull);
	if (isnull)
	{
		SPI_freetuptable(SPI_tuptable);
		SPI_freeplan(plan);
		return;
	}

	arr = DatumGetArrayTypeP(value);
	deconstruct_array(arr, NAMEOID, NAMEDATALEN, false, TYPALIGN_CHAR,
					  &names, &elemnulls, &nnames);

	entry->compare = (AttrNumber *)
		MemoryContextAlloc(cxt, Max(tupdesc->natts, 1) * sizeof(AttrNumber));
	for (i = 0; i < tupdesc->natts; i++)
	{
		Form_pg_attribute attr = TupleDescAttr(tupdesc, i);
		bool		ignored = false;

		if (skip_attribute(attr))
			continue;
		for (k = 0; k < nnames; k++)
		{
			if (!elemnulls[k] &&
				strcmp(NameStr(attr->attname), NameStr(*DatumGetName(names[k]))) == 0)
			{
				ignored = true;
				break;
			}
		}
		if (!ignored)
			entry->compare[entry->ncompare++] = attr->attnum;
	}
	entry->filter_updates = true;

	SPI_freetuptable(SPI_tuptable);
	SPI_freeplan(plan);
}

/*
 * Return the cached INSERT plan for the source relation, building it if the
 * cache has no valid entry. Must be called with SPI connected.
 *
 * The statement is:
 *   INSERT INTO "schema"."table_audit" (audit_operation, col1, ...)
 *   VALUES ($1, $2, ...)
 * with $1 = operation (text) and one parameter per audited source column,
 * typed with the source column's type.
 */
static AuditPlanEntry *
get_audit_plan(Oid relid, TupleDesc tupdesc, const char *audit_table,
			   AuditPlanEntry *private_entry)
{
	AuditPlanEntry *entry;
	bool		found;
	bool		keep = true;
	StringInfoData cols;
	StringInfoData vals;
	StringInfoData query;
	Oid		   *argtypes;
	int			natts = tupdesc->natts;
	int			nparams;
	int			paramidx;
	int			i;

	if (sweep_needed)
		sweep_stale_plans(relid);

	entry = (AuditPlanEntry *) hash_search(audit_plan_cache, &relid,
										   HASH_ENTER, &found);
	if (!found)
	{
		entry->valid = false;
		entry->plan = NULL;
		entry->nparams = 0;
		entry->natts = 0;
		entry->in_use = 0;
		entry->filter_updates = false;
		entry->ncompare = 0;
		entry->compare = NULL;
		/* if SPI_prepare below fails, the empty entry is swept next time */
		sweep_needed = true;
	}

	if (entry->valid && entry->plan != NULL && entry->natts == natts)
		return entry;

	/*
	 * Stale or new: drop the old plan (outside the invalidation callback).
	 * A stale plan that is still executing (this trigger fired from inside
	 * its own audit INSERT, and the relcache invalidation arrived in
	 * between) cannot be replaced in place: leave it for the sweep once its
	 * caller returns, and prepare a private plan for this call only. It
	 * lives in the current SPI context and goes away with SPI_finish().
	 */
	if (entry->in_use > 0)
	{
		entry = private_entry;
		memset(entry, 0, sizeof(AuditPlanEntry));
		entry->relid = relid;
		keep = false;
	}
	else
	{
		entry->valid = false;
		if (entry->plan != NULL)
		{
			SPI_freeplan(entry->plan);
			entry->plan = NULL;
		}
		if (entry->compare != NULL)
		{
			pfree(entry->compare);
			entry->compare = NULL;
		}
		entry->filter_updates = false;
		entry->ncompare = 0;
	}

	/*
	 * Mark the entry valid before building it, not after: reading the
	 * registry and preparing the INSERT take locks, and taking a lock
	 * processes pending invalidations. One for this relation that arrives
	 * mid-build (set_ignore_columns() committed after the registry was read)
	 * must leave the entry stale, so the next call rebuilds it; setting
	 * valid at the end would swallow it. A build that fails leaves plan NULL,
	 * which forces a rebuild too.
	 */
	entry->valid = true;

	load_update_filter(entry, relid, tupdesc, audit_table,
					   keep ? TopMemoryContext : CurrentMemoryContext);

	/* Count audited columns */
	nparams = 1;
	for (i = 0; i < natts; i++)
	{
		if (!skip_attribute(TupleDescAttr(tupdesc, i)))
			nparams++;
	}

	argtypes = (Oid *) palloc(nparams * sizeof(Oid));
	initStringInfo(&cols);
	initStringInfo(&vals);

	argtypes[0] = TEXTOID;
	appendStringInfoString(&cols, "audit_operation");
	appendStringInfoString(&vals, "$1");

	paramidx = 1;
	for (i = 0; i < natts; i++)
	{
		Form_pg_attribute attr = TupleDescAttr(tupdesc, i);

		if (skip_attribute(attr))
			continue;

		appendStringInfo(&cols, ", %s", quote_identifier(NameStr(attr->attname)));
		appendStringInfo(&vals, ", $%d", paramidx + 1);
		argtypes[paramidx] = attr->atttypid;
		paramidx++;
	}

	initStringInfo(&query);
	appendStringInfo(&query, "INSERT INTO %s (%s) VALUES (%s)",
					 audit_table, cols.data, vals.data);

	entry->plan = SPI_prepare(query.data, nparams, argtypes);
	if (entry->plan == NULL)
		elog(ERROR, "pgaudix: SPI_prepare failed: %s",
			 SPI_result_code_string(SPI_result));
	if (keep && SPI_keepplan(entry->plan) != 0)
		elog(ERROR, "pgaudix: SPI_keepplan failed");

	entry->nparams = nparams;
	entry->natts = natts;

	pfree(cols.data);
	pfree(vals.data);
	pfree(query.data);
	pfree(argtypes);

	return entry;
}

/*
 * Insert one audit row into the audit table.
 *
 * entry: the plan for the source relation (get_audit_plan())
 * operation: one of "I", "U", "D"
 * tuple: the row data to record
 * tupdesc: the source relation's tuple descriptor
 */
static void
insert_audit_row(AuditPlanEntry *entry, const char *operation, HeapTuple tuple,
				 TupleDesc tupdesc)
{
	int			natts = tupdesc->natts;
	Datum	   *values;
	char	   *nulls;
	int			paramidx;
	int			i;
	int			ret;

	/* palloc never returns NULL — it ereports on OOM */
	values = (Datum *) palloc(entry->nparams * sizeof(Datum));
	nulls = (char *) palloc(entry->nparams * sizeof(char));

	/* $1 = audit_operation */
	values[0] = CStringGetTextDatum(operation);
	nulls[0] = ' ';

	/* Data columns from the tuple, in the order the plan was built */
	paramidx = 1;
	for (i = 0; i < natts; i++)
	{
		Form_pg_attribute attr = TupleDescAttr(tupdesc, i);
		bool		isnull;
		Datum		val;

		if (skip_attribute(attr))
			continue;

		if (paramidx >= entry->nparams)
			elog(ERROR, "pgaudix: cached plan does not match the tuple descriptor");

		val = heap_getattr(tuple, attr->attnum, tupdesc, &isnull);

		if (isnull)
		{
			values[paramidx] = (Datum) 0;
			nulls[paramidx] = 'n';
		}
		else
		{
			values[paramidx] = val;
			nulls[paramidx] = ' ';
		}

		paramidx++;
	}

	if (paramidx != entry->nparams)
		elog(ERROR, "pgaudix: cached plan does not match the tuple descriptor");

	entry->in_use++;
	PG_TRY();
	{
		ret = SPI_execute_plan(entry->plan, values, nulls, false, 0);
	}
	PG_FINALLY();
	{
		entry->in_use--;
	}
	PG_END_TRY();
	if (ret != SPI_OK_INSERT)
		elog(ERROR, "pgaudix: audit INSERT failed (SPI returned %d)", ret);

	pfree(values);
	pfree(nulls);
}

/*
 * Are two non-NULL values of a column the same value, byte for byte?
 *
 * The comparison is binary (datumIsEqual()), not the type's equality
 * operator: an audit log must not lose a change that the operator would call
 * equal ('A' = 'a' in citext, 1.0 = 1.00 in numeric) and not every type has
 * one (json, point). Varlena values are compared after detoasting, since the
 * same value can be stored compressed, out of line or with a short header
 * depending on how it got into the tuple.
 */
static bool
values_identical(Datum a, Datum b, Form_pg_attribute attr)
{
	struct varlena *va;
	struct varlena *vb;
	struct varlena *da;
	struct varlena *db;
	bool		result;

	if (attr->attlen != -1)
		return datumIsEqual(a, b, attr->attbyval, attr->attlen);

	va = (struct varlena *) DatumGetPointer(a);
	vb = (struct varlena *) DatumGetPointer(b);

	/*
	 * A column the UPDATE did not assign keeps its TOAST pointer: same value
	 * without fetching it.
	 */
	if (VARATT_IS_EXTERNAL_ONDISK(va) && VARATT_IS_EXTERNAL_ONDISK(vb))
	{
		struct varatt_external ea;
		struct varatt_external eb;

		VARATT_EXTERNAL_GET_POINTER(ea, va);
		VARATT_EXTERNAL_GET_POINTER(eb, vb);
		if (ea.va_valueid == eb.va_valueid && ea.va_toastrelid == eb.va_toastrelid)
			return true;
	}

	/* Different raw sizes: different values, no need to detoast */
	if (toast_raw_datum_size(a) != toast_raw_datum_size(b))
		return false;

	da = pg_detoast_datum_packed(va);
	db = pg_detoast_datum_packed(vb);
	result = VARSIZE_ANY_EXHDR(da) == VARSIZE_ANY_EXHDR(db) &&
		memcmp(VARDATA_ANY(da), VARDATA_ANY(db), VARSIZE_ANY_EXHDR(da)) == 0;
	if (da != va)
		pfree(da);
	if (db != vb)
		pfree(db);
	return result;
}

/*
 * Does the UPDATE change any compared column (entry->compare)? NULL and a
 * value are different; two NULLs are the same (IS DISTINCT FROM semantics).
 */
static bool
update_changes_compared_columns(AuditPlanEntry *entry, HeapTuple oldtuple,
								HeapTuple newtuple, TupleDesc tupdesc)
{
	int			i;

	for (i = 0; i < entry->ncompare; i++)
	{
		AttrNumber	attnum = entry->compare[i];
		Form_pg_attribute attr = TupleDescAttr(tupdesc, attnum - 1);
		bool		oldnull;
		bool		newnull;
		Datum		oldval;
		Datum		newval;

		oldval = heap_getattr(oldtuple, attnum, tupdesc, &oldnull);
		newval = heap_getattr(newtuple, attnum, tupdesc, &newnull);

		if (oldnull != newnull)
			return true;
		if (oldnull)
			continue;
		if (!values_identical(oldval, newval, attr))
			return true;
	}
	return false;
}

/*
 * pgaudix_invalidate_plan_cache(regclass) - make every backend rebuild its
 * cached audit plan (and UPDATE filter) for the relation, after the
 * transaction commits. Used by set_ignore_columns().
 */
Datum
pgaudix_invalidate_plan_cache(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OID(0);

	CacheInvalidateRelcacheByRelid(relid);
	PG_RETURN_VOID();
}

/*
 * pgaudix_column_attnum(regclass, name) - attnum of a live column, or NULL.
 *
 * Read through the syscache, which reflects the latest committed catalog
 * once the caller holds a lock on the relation, unlike a query on
 * pg_attribute, which a REPEATABLE READ transaction answers from its older
 * snapshot. Used by ignore_columns_of().
 */
Datum
pgaudix_column_attnum(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OID(0);
	Name		colname = PG_GETARG_NAME(1);
	AttrNumber	attnum;

	attnum = get_attnum(relid, NameStr(*colname));
	if (attnum == InvalidAttrNumber)
		PG_RETURN_NULL();
	PG_RETURN_INT16(attnum);
}

/*
 * pgaudix_trigger - DML audit trigger function.
 *
 * Called as an AFTER ROW trigger. Receives the fully-qualified
 * audit table name as tgargs[0].
 *
 * For INSERT: inserts one row with operation 'I' and NEW values.
 * For DELETE: inserts one row with operation 'D' and OLD values.
 * For UPDATE: inserts one row with operation 'U' and NEW values, unless
 * the registration sets ignore_columns and no other column changed.
 */
Datum
pgaudix_trigger(PG_FUNCTION_ARGS)
{
	TriggerData *trigdata = (TriggerData *) fcinfo->context;
	TupleDesc	tupdesc;
	Oid			relid;
	const char *audit_table;
	HeapTuple	rettuple;
	AuditPlanEntry *entry;
	AuditPlanEntry private_entry;

	/* Verify we are called as a trigger */
	if (!CALLED_AS_TRIGGER(fcinfo))
		elog(ERROR, "pgaudix_trigger: not called by trigger manager");

	/* Must be an AFTER ROW trigger */
	if (!TRIGGER_FIRED_AFTER(trigdata->tg_event))
		elog(ERROR, "pgaudix_trigger: must be fired AFTER");
	if (!TRIGGER_FIRED_FOR_ROW(trigdata->tg_event))
		elog(ERROR, "pgaudix_trigger: must be fired FOR EACH ROW");

	/* Get the audit table name from trigger arguments */
	if (trigdata->tg_trigger->tgnargs < 1)
		elog(ERROR, "pgaudix_trigger: must have audit table name as argument");
	audit_table = trigdata->tg_trigger->tgargs[0];

	/*
	 * Validate the audit table argument looks like a quoted "schema"."table"
	 * identifier. This prevents SQL injection if someone tampers with
	 * pg_trigger.tgargs directly. The enable() function always produces
	 * this form using explicit double-quoting.
	 */
	{
		const char *p = audit_table;

		if (*p != '"')
			elog(ERROR, "pgaudix_trigger: invalid audit table name format");

		/* scan past first quoted identifier (handles "" escape) */
		p++;
		while (*p)
		{
			if (*p == '"')
			{
				if (*(p + 1) == '"')	/* escaped "" */
				{
					p += 2;
					continue;
				}
				break;					/* closing quote */
			}
			p++;
		}
		if (*p != '"')
			elog(ERROR, "pgaudix_trigger: invalid audit table name format");
		p++;

		/* expect a dot separator */
		if (*p != '.')
			elog(ERROR, "pgaudix_trigger: invalid audit table name format");
		p++;

		/* second quoted identifier */
		if (*p != '"')
			elog(ERROR, "pgaudix_trigger: invalid audit table name format");
		p++;
		while (*p)
		{
			if (*p == '"')
			{
				if (*(p + 1) == '"')
				{
					p += 2;
					continue;
				}
				break;
			}
			p++;
		}
		if (*p != '"')
			elog(ERROR, "pgaudix_trigger: invalid audit table name format");
		p++;

		/* must be end of string */
		if (*p != '\0')
			elog(ERROR, "pgaudix_trigger: invalid audit table name format");
	}

	tupdesc = trigdata->tg_relation->rd_att;
	relid = RelationGetRelid(trigdata->tg_relation);

	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "pgaudix_trigger: SPI_connect failed");

	entry = get_audit_plan(relid, tupdesc, audit_table, &private_entry);

	if (TRIGGER_FIRED_BY_INSERT(trigdata->tg_event))
	{
		insert_audit_row(entry, AUDIT_OP_INSERT, trigdata->tg_trigtuple, tupdesc);
		rettuple = trigdata->tg_trigtuple;
	}
	else if (TRIGGER_FIRED_BY_DELETE(trigdata->tg_event))
	{
		insert_audit_row(entry, AUDIT_OP_DELETE, trigdata->tg_trigtuple, tupdesc);
		rettuple = trigdata->tg_trigtuple;
	}
	else if (TRIGGER_FIRED_BY_UPDATE(trigdata->tg_event))
	{
		if (!entry->filter_updates ||
			update_changes_compared_columns(entry, trigdata->tg_trigtuple,
											trigdata->tg_newtuple, tupdesc))
			insert_audit_row(entry, AUDIT_OP_UPDATE, trigdata->tg_newtuple, tupdesc);
		rettuple = trigdata->tg_newtuple;
	}
	else
	{
		elog(ERROR, "pgaudix_trigger: unknown trigger event");
		rettuple = NULL; /* keep compiler quiet */
	}

	SPI_finish();

	return PointerGetDatum(rettuple);
}
