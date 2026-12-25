/*
 * ri.c
 *
 * Referential integrity for references ("checked references").
 *
 * PostgreSQL's foreign keys cannot target an inheritance hierarchy: a key
 * that lives in a child table is invisible to them.  A reference names the
 * table holding its target, so integrity can be enforced with exactly the
 * machinery the built-in foreign keys use - row triggers that run a key
 * locking query through SPI - only with the target table chosen per value
 * instead of per constraint.
 *
 * Two triggers cooperate:
 *
 *   ri_check   on the referencing table, AFTER INSERT OR UPDATE OF <col>.
 *              Locks the target object FOR KEY SHARE, or fails.
 *
 *   ri_guard   on every table of the target hierarchy, AFTER DELETE OR
 *              UPDATE and AFTER TRUNCATE.  Finds all checked reference
 *              columns whose scope covers the table and applies their ON
 *              DELETE action.
 *
 * Nothing is stored outside pg_trigger and pg_constraint: the referencing
 * column is the trigger's UPDATE OF column, the action is its argument and
 * the scope is the column's is_of() CHECK constraint.  The snapshot rules
 * follow src/backend/utils/adt/ri_triggers.c.
 */
#include "pg_objects.h"

#include "access/genam.h"
#include "access/relation.h"
#include "catalog/pg_inherits.h"
#include "commands/comment.h"
#include "commands/trigger.h"
#include "utils/guc.h"
#include "catalog/pg_type.h"
#include "nodes/bitmapset.h"
#include "optimizer/optimizer.h"
#include "utils/acl.h"
#include "access/htup_details.h"
#include "access/sysattr.h"
#include "access/table.h"
#include "access/tableam.h"
#include "access/xact.h"
#include "catalog/indexing.h"
#include "catalog/pg_am.h"
#include "catalog/pg_class.h"
#include "catalog/pg_constraint.h"
#include "catalog/pg_operator.h"
#include "catalog/pg_trigger.h"
#include "commands/trigger.h"
#include "executor/spi.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "nodes/nodeFuncs.h"
#include "parser/parse_func.h"
#include "storage/lmgr.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/hsearch.h"
#include "utils/inval.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"

/* inheritance chains deeper than this are not followed (guards against cycles in a damaged catalog) */
#define MAX_HIERARCHY_DEPTH 64

/* the triggers install_guard() puts on every class table */
#define N_GUARD_TRIGGERS 4

PG_FUNCTION_INFO_V1(objects_ri_check);
PG_FUNCTION_INFO_V1(objects_ri_guard);
PG_FUNCTION_INFO_V1(objects_column_scope_sql);
PG_FUNCTION_INFO_V1(objects_constraint_scope);

#define RI_ACTION_RESTRICT	'r'
#define RI_ACTION_CASCADE	'c'
#define RI_ACTION_SETNULL	'n'

typedef enum RIQueryKind
{
	RIQ_LOCK_TARGET,			/* SELECT ... FOR KEY SHARE on the class table */
	RIQ_FIND_REFERRER,			/* SELECT ... FOR KEY SHARE on the referrer */
	RIQ_CASCADE,				/* DELETE referrers */
	RIQ_SETNULL,				/* UPDATE referrers */
	/* the same three for every object of one table at once (TRUNCATE) */
	RIQ_FIND_REFERRER_OF_CLASS,
	RIQ_CASCADE_CLASS,
	RIQ_SETNULL_CLASS,
	/* are there any left?  Locks nothing, so that SELECT is enough */
	RIQ_REMAINS,
	RIQ_REMAINS_OF_CLASS,
} RIQueryKind;

/*
 * References order by table first, so "all references into one table" is
 * the range [table:min, table:max] and can use the referrer's index.
 */
#define RI_CLASS_RANGE \
	"x.%s OPERATOR(" OBJECTS_SCHEMA ".>=) $1 AND x.%s OPERATOR(" OBJECTS_SCHEMA ".<=) $2"

typedef struct RIPlanKey
{
	Oid			relid;
	int32		attno;
	int32		kind;
} RIPlanKey;

typedef struct RIPlanEntry
{
	RIPlanKey	key;
	SPIPlanPtr	plan;
} RIPlanEntry;

/* One checked reference column somewhere in the database. */
typedef struct Referrer
{
	Oid			relid;
	AttrNumber	attno;
	char		action;
	Oid			scope;			/* InvalidOid if the column has no scope */
} Referrer;

static HTAB *ri_plan_hash = NULL;

static Referrer *referrers = NULL;
static int	nreferrers = 0;
static bool referrers_valid = false;
static uint64 ri_inval_counter = 0;
static bool ri_callback_registered = false;
static bool ri_xact_callback_registered = false;

/*
 * Saved plans that have been replaced or whose table is gone.  A plan may
 * still be executing further up the stack (a trigger fired by one of our
 * queries can lead back here for the same table), so it is not freed on the
 * spot but when the transaction ends, when nothing can be executing.
 */
static List *ri_retired_plans = NIL;

static void
ri_retire_plan(SPIPlanPtr plan)
{
	MemoryContext old = MemoryContextSwitchTo(CacheMemoryContext);

	ri_retired_plans = lappend(ri_retired_plans, plan);
	MemoryContextSwitchTo(old);
}

static void
ri_xact_callback(XactEvent event, void *arg)
{
	ListCell   *lc;
	List	   *retired;

	if (event != XACT_EVENT_COMMIT && event != XACT_EVENT_ABORT)
		return;
	/* detached first: an error part-way must not leave freed plans listed */
	retired = ri_retired_plans;
	ri_retired_plans = NIL;
	foreach(lc, retired)
		(void) SPI_freeplan((SPIPlanPtr) lfirst(lc));
	list_free(retired);
}

static void
ri_relcache_callback(Datum arg, Oid relid)
{
	/*
	 * Creating, dropping or disabling a trigger and adding or dropping a
	 * constraint all invalidate the relcache entry of the table concerned,
	 * but we cannot tell from here whether it concerns us.  Rebuilding is
	 * one scan of pg_trigger, so just do it.
	 */
	referrers_valid = false;
	ri_inval_counter++;
}

static void
ri_init(void)
{
	HASHCTL		ctl;

	if (!ri_callback_registered)
	{
		CacheRegisterRelcacheCallback(ri_relcache_callback, (Datum) 0);
		ri_callback_registered = true;
	}
	if (!ri_xact_callback_registered)
	{
		RegisterXactCallback(ri_xact_callback, NULL);
		ri_xact_callback_registered = true;
	}
	if (ri_plan_hash == NULL)
	{
		ctl.keysize = sizeof(RIPlanKey);
		ctl.entrysize = sizeof(RIPlanEntry);
		ctl.hcxt = CacheMemoryContext;
		ri_plan_hash = hash_create("pg_objects RI plans", 64, &ctl,
								   HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
	}
}

static Oid
rel_owner(Oid relid)
{
	HeapTuple	tup = SearchSysCache1(RELOID, ObjectIdGetDatum(relid));
	Oid			owner;

	if (!HeapTupleIsValid(tup))
		elog(ERROR, "cache lookup failed for relation %u", relid);
	owner = ((Form_pg_class) GETSTRUCT(tup))->relowner;
	ReleaseSysCache(tup);
	return owner;
}

/*
 * Our queries name the table they run against.  Lock it by OID first, with
 * the lock the query takes anyway: from then on it cannot be renamed, moved
 * or dropped, so the name the query is built from, and a saved plan found
 * valid, mean this table and no other that has taken its name meanwhile.
 * (LockRelationOid() also absorbs pending invalidations, so the catalog
 * caches consulted afterwards are current.)  Returns false, holding no lock,
 * if the table or the column is gone.
 */
static bool
ri_pin_table(Oid relid, AttrNumber attno, LOCKMODE lockmode)
{
	HeapTuple	tup;
	bool		usable = false;

	LockRelationOid(relid, lockmode);
	if (get_rel_relkind(relid) == RELKIND_RELATION)
	{
		tup = SearchSysCache2(ATTNUM, ObjectIdGetDatum(relid), Int16GetDatum(attno));
		if (HeapTupleIsValid(tup))
		{
			Form_pg_attribute att = (Form_pg_attribute) GETSTRUCT(tup);

			/* a ref: the queries compare it with one */
			usable = !att->attisdropped && att->atttypid == objects_ref_type_oid();
			ReleaseSysCache(tup);
		}
	}
	if (!usable)
		UnlockRelationOid(relid, lockmode);
	return usable;
}

/*
 * Forget the saved plans of tables that no longer exist; nothing would ever
 * ask for them again, and a session that lives through many dropped tables
 * would accumulate them.
 */
static void
ri_sweep_plans(void)
{
	HASH_SEQ_STATUS seq;
	RIPlanEntry *entry;

	if (ri_plan_hash == NULL)
		return;
	hash_seq_init(&seq, ri_plan_hash);
	while ((entry = (RIPlanEntry *) hash_seq_search(&seq)) != NULL)
	{
		if (SearchSysCacheExists1(RELOID, ObjectIdGetDatum(entry->key.relid)))
			continue;
		if (entry->plan != NULL)
			ri_retire_plan(entry->plan);
		(void) hash_search(ri_plan_hash, &entry->key, HASH_REMOVE, NULL);
	}
}

/*
 * Get (building if needed) the saved plan for one of our queries against
 * (relid, attno).  Must be called inside an SPI context, with the table
 * pinned by ri_pin_table().
 */
static SPIPlanPtr
ri_get_plan(Oid relid, AttrNumber attno, RIQueryKind kind)
{
	RIPlanKey	key;
	RIPlanEntry *entry;
	bool		found;
	StringInfoData sql;
	char	   *relname;
	const char *attname;
	Oid			argtypes[2];
	int			nargs = 1;
	SPIPlanPtr	plan;
	Oid			save_userid;
	int			save_sec_context;

	memset(&key, 0, sizeof(key));
	key.relid = relid;
	key.attno = attno;
	key.kind = (int32) kind;

	/*
	 * The entry is made before the plan: running out of memory here must not
	 * strand a saved plan that nothing points to.
	 */
	entry = (RIPlanEntry *) hash_search(ri_plan_hash, &key, HASH_ENTER, &found);
	if (!found)
		entry->plan = NULL;
	if (entry->plan != NULL && SPI_plan_is_valid(entry->plan))
		return entry->plan;
	if (entry->plan != NULL)
	{
		ri_retire_plan(entry->plan);
		entry->plan = NULL;
	}

	{
		char	   *rel = get_rel_name(relid);
		char	   *nsp = get_namespace_name(get_rel_namespace(relid));

		/* cannot happen with the table pinned */
		if (rel == NULL || nsp == NULL)
			ereport(ERROR,
					(errcode(ERRCODE_UNDEFINED_TABLE),
					 errmsg("relation with OID %u does not exist", relid)));
		relname = quote_qualified_identifier(nsp, rel);
	}
	attname = quote_identifier(get_attname(relid, attno, false));

	initStringInfo(&sql);
	switch (kind)
	{
		case RIQ_LOCK_TARGET:
		case RIQ_FIND_REFERRER:
			appendStringInfo(&sql,
							 "SELECT 1 FROM ONLY %s x WHERE x.%s OPERATOR(" OBJECTS_SCHEMA ".=) $1 FOR KEY SHARE OF x",
							 relname, attname);
			break;
		case RIQ_CASCADE:
			appendStringInfo(&sql,
							 "DELETE FROM ONLY %s x WHERE x.%s OPERATOR(" OBJECTS_SCHEMA ".=) $1",
							 relname, attname);
			break;
		case RIQ_SETNULL:
			appendStringInfo(&sql,
							 "UPDATE ONLY %s x SET %s = NULL WHERE x.%s OPERATOR(" OBJECTS_SCHEMA ".=) $1",
							 relname, attname, attname);
			break;
		case RIQ_FIND_REFERRER_OF_CLASS:
			appendStringInfo(&sql,
							 "SELECT 1 FROM ONLY %s x WHERE " RI_CLASS_RANGE " FOR KEY SHARE OF x",
							 relname, attname, attname);
			nargs = 2;
			break;
		case RIQ_CASCADE_CLASS:
			appendStringInfo(&sql,
							 "DELETE FROM ONLY %s x WHERE " RI_CLASS_RANGE,
							 relname, attname, attname);
			nargs = 2;
			break;
		case RIQ_REMAINS:
			appendStringInfo(&sql,
							 "SELECT 1 FROM ONLY %s x WHERE x.%s OPERATOR(" OBJECTS_SCHEMA ".=) $1",
							 relname, attname);
			break;
		case RIQ_REMAINS_OF_CLASS:
			appendStringInfo(&sql,
							 "SELECT 1 FROM ONLY %s x WHERE " RI_CLASS_RANGE,
							 relname, attname, attname);
			nargs = 2;
			break;
		case RIQ_SETNULL_CLASS:
			appendStringInfo(&sql,
							 "UPDATE ONLY %s x SET %s = NULL WHERE " RI_CLASS_RANGE,
							 relname, attname, attname, attname);
			nargs = 2;
			break;
	}

	/* plan as the owner of the table, as the built-in RI triggers do */
	argtypes[0] = argtypes[1] = objects_ref_type_oid();
	GetUserIdAndSecContext(&save_userid, &save_sec_context);
	SetUserIdAndSecContext(rel_owner(relid),
						   save_sec_context | SECURITY_LOCAL_USERID_CHANGE |
						   SECURITY_NOFORCE_RLS);
	plan = SPI_prepare(sql.data, nargs, argtypes);
	SetUserIdAndSecContext(save_userid, save_sec_context);
	if (plan == NULL)
		elog(ERROR, "SPI_prepare returned %s for %s",
			 SPI_result_code_string(SPI_result), sql.data);
	pfree(sql.data);

	/*
	 * Preparing can run code that comes back here and fills, or removes, the
	 * entry, so it is looked up again.  Only when nothing can fail any more
	 * is the plan made permanent.
	 */
	entry = (RIPlanEntry *) hash_search(ri_plan_hash, &key, HASH_ENTER, &found);
	if (found && entry->plan != NULL)
		ri_retire_plan(entry->plan);
	entry->plan = NULL;
	if (SPI_keepplan(plan) != 0)
		elog(ERROR, "SPI_keepplan failed");
	entry->plan = plan;
	return plan;
}

/*
 * Run one of our queries against (relid, attno), a table the caller has
 * pinned, inside an SPI context.  With detect_new_rows, a transaction-snapshot
 * (REPEATABLE READ or SERIALIZABLE) transaction looks with a fresh snapshot
 * and fails with a serialization error if that reveals rows its own
 * snapshot cannot see - otherwise it could delete an object that a
 * concurrent, already committed transaction has just referenced.
 *
 * Row triggers of the rows a cascading action touches are normally left
 * queued for the statement that fired us (fire_triggers = false), like the
 * built-in RI triggers do.
 */
static uint64
ri_execute2(Oid relid, AttrNumber attno, RIQueryKind kind, Datum value, Datum value2,
			bool detect_new_rows, bool fire_triggers, int expect, long limit)
{
	SPIPlanPtr	plan;
	Oid			owner = rel_owner(relid);
	Snapshot	test_snapshot = InvalidSnapshot;
	Snapshot	crosscheck_snapshot = InvalidSnapshot;
	Datum		values[2];
	char		nulls[2] = {' ', ' '};
	Oid			save_userid;
	int			save_sec_context;
	int			rc;
	char	   *schema;
	char	   *schema_after;

	values[0] = value;
	values[1] = value2;

	if (IsolationUsesXactSnapshot() && detect_new_rows)
	{
		CommandCounterIncrement();
		test_snapshot = GetLatestSnapshot();
		crosscheck_snapshot = GetTransactionSnapshot();
	}

	/*
	 * The plan last: the table's schema is not locked and can be renamed, and
	 * the plan, once found valid, should not meet that news before it runs.
	 */
	schema = get_namespace_name(get_rel_namespace(relid));
	plan = ri_get_plan(relid, attno, kind);
	GetUserIdAndSecContext(&save_userid, &save_sec_context);
	SetUserIdAndSecContext(owner,
						   save_sec_context | SECURITY_LOCAL_USERID_CHANGE |
						   SECURITY_NOFORCE_RLS);
	rc = SPI_execute_snapshot(plan, values, nulls,
							  test_snapshot, crosscheck_snapshot,
							  false, fire_triggers, limit);
	SetUserIdAndSecContext(save_userid, save_sec_context);

	/*
	 * If it did meet it, the query was parsed again and has looked for the
	 * table under its old name, where there may be another by now.
	 */
	schema_after = get_namespace_name(get_rel_namespace(relid));
	if (schema == NULL || schema_after == NULL || strcmp(schema, schema_after) != 0)
		ereport(ERROR,
				(errcode(ERRCODE_T_R_SERIALIZATION_FAILURE),
				 errmsg("the schema of table \"%s\" was renamed while references were being checked",
						get_rel_name(relid)),
				 errhint("Retry the transaction.")));
	pfree(schema);
	pfree(schema_after);

	if (rc < 0)
		elog(ERROR, "SPI_execute_snapshot returned %s", SPI_result_code_string(rc));
	if (rc != expect)
		ereport(ERROR,
				(errcode(ERRCODE_INTERNAL_ERROR),
				 errmsg("reference integrity query gave unexpected result"),
				 errhint("This is most likely due to a rule having rewritten the query.")));
	return SPI_processed;
}

static uint64
ri_execute(Oid relid, AttrNumber attno, RIQueryKind kind, Datum value,
		   bool detect_new_rows, int expect, long limit)
{
	return ri_execute2(relid, attno, kind, value, (Datum) 0, detect_new_rows, false,
					   expect, limit);
}

/*
 * After ON DELETE CASCADE or SET NULL: is the referrer really rid of the
 * references?  A BEFORE trigger of its own can suppress the action, or a
 * rule replace it.  Foreign keys leave a dangling reference then; we do not.
 */
static void
ri_verify_action(const Referrer *r, RIQueryKind find, Datum value, Datum value2,
				 const char *pk_name)
{
	if (ri_execute2(r->relid, r->attno, find, value, value2, true, false,
					SPI_OK_SELECT, 1) == 0)
		return;
	ereport(ERROR,
			(errcode(ERRCODE_FOREIGN_KEY_VIOLATION),
			 errmsg("references to objects of table \"%s\" remain in \"%s\" of table \"%s\" after its ON DELETE action",
					pk_name, get_attname(r->relid, r->attno, false),
					get_rel_name(r->relid)),
			 errhint("A trigger on table \"%s\" may have suppressed the action.",
					 get_rel_name(r->relid))));
}

static char *
ref_to_cstring(Datum value)
{
	Oid			typoutput;
	bool		isvarlena;

	getTypeOutputInfo(objects_ref_type_oid(), &typoutput, &isvarlena);
	return OidOutputFunctionCall(typoutput, value);
}

/*
 * The owner of a table that may be gone (no lock is held on it): false then.
 */
static bool
rel_owner_if_exists(Oid relid, Oid *owner)
{
	HeapTuple	tup = SearchSysCache1(RELOID, ObjectIdGetDatum(relid));

	if (!HeapTupleIsValid(tup))
		return false;
	*owner = ((Form_pg_class) GETSTRUCT(tup))->relowner;
	ReleaseSysCache(tup);
	return true;
}

/*
 * May a table owned by fk_owner, whose reference column is scoped to scope
 * (or unscoped), hold checked references to objects of pk_relid?
 */
static bool
ri_may_reference(Oid fk_relid, Oid fk_owner, Oid scope, Oid pk_relid)
{
	bool		missing = false;

	/* neither table is necessarily locked: one that is gone grants nothing */
	if (pg_class_aclcheck_ext(pk_relid, fk_owner, ACL_REFERENCES, &missing) == ACLCHECK_OK &&
		!missing)
		return true;
	missing = false;
	if (OidIsValid(scope) && scope != pk_relid &&
		SearchSysCacheExists1(RELOID, ObjectIdGetDatum(scope)) &&
		objects_is_subclass(pk_relid, scope) &&
		pg_class_aclcheck_ext(scope, fk_owner, ACL_REFERENCES, &missing) == ACLCHECK_OK &&
		!missing)
		return true;
	return false;
}

/*
 * The column a recheck trigger watches: the one its WHEN clause mentions.
 * Remembered per call site.
 */
typedef struct WhenColumn
{
	Oid			tgoid;
	AttrNumber	attno;
} WhenColumn;

static AttrNumber
ri_when_column(FunctionCallInfo fcinfo, Trigger *trigger)
{
	WhenColumn *wc = (WhenColumn *) fcinfo->flinfo->fn_extra;

	if (wc == NULL || wc->tgoid != trigger->tgoid)
	{
		AttrNumber	attno = 0;

		if (trigger->tgqual != NULL)
		{
			List	   *vars = pull_var_clause(stringToNode(trigger->tgqual), 0);

			if (vars != NIL)
				attno = ((Var *) linitial(vars))->varattno;
		}
		if (wc == NULL)
			wc = (WhenColumn *) MemoryContextAlloc(fcinfo->flinfo->fn_mcxt,
												   sizeof(WhenColumn));
		wc->tgoid = trigger->tgoid;
		wc->attno = attno;
		fcinfo->flinfo->fn_extra = wc;
	}
	return wc->attno;
}

/* ---- ri_check: the referencing side ---- */

/*
 * Does a row a trigger event tells of still exist with this reference?
 *
 * Another trigger, a function in RETURNING or, if the check is deferred, any
 * later statement can have changed the row again before the event is handled.
 * If that changed the reference, the change has an event of its own; if it
 * changed another column, it has none, and this event is the only one.  So it
 * is the row's current version that counts.
 */
static bool
row_still_has_ref(Relation rel, TupleTableSlot *slot, AttrNumber attno, ObjRef *ref)
{
	ItemPointerData tid = slot->tts_tid;
	TableScanDesc scan;
	TupleTableSlot *latest;
	Datum		value;
	bool		isnull;
	bool		result;

	if (table_tuple_satisfies_snapshot(rel, slot, SnapshotSelf))
		return true;

	scan = table_beginscan_tid(rel, SnapshotSelf);
	table_tuple_get_latest_tid(scan, &tid);
	table_endscan(scan);
	if (ItemPointerEquals(&tid, &slot->tts_tid))
		return false;			/* deleted */

	latest = table_slot_create(rel, NULL);
	if (!table_tuple_fetch_row_version(rel, &tid, SnapshotSelf, latest))
		elog(ERROR, "could not fetch the current version of a row of \"%s\"",
			 RelationGetRelationName(rel));
	value = slot_getattr(latest, attno, &isnull);
	result = !isnull && objref_cmp(DatumGetObjRefP(value), ref) == 0;
	ExecDropSingleTupleTableSlot(latest);
	return result;
}

Datum
objects_ri_check(PG_FUNCTION_ARGS)
{
	TriggerData *trigdata = (TriggerData *) fcinfo->context;
	Relation	fk_rel;
	TupleTableSlot *newslot;
	AttrNumber	attno;
	Datum		value;
	bool		isnull;
	ObjRef	   *ref;
	Relation	target;
	ClassInfo  *info = NULL;
	uint64		nfound = 0;

	if (!CALLED_AS_TRIGGER(fcinfo))
		ereport(ERROR,
				(errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
				 errmsg("function \"%s\" was not called by trigger manager", "ri_check")));
	if (!TRIGGER_FIRED_AFTER(trigdata->tg_event) ||
		!TRIGGER_FIRED_FOR_ROW(trigdata->tg_event) ||
		(!TRIGGER_FIRED_BY_INSERT(trigdata->tg_event) &&
		 !TRIGGER_FIRED_BY_UPDATE(trigdata->tg_event)))
		ereport(ERROR,
				(errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
				 errmsg("function \"%s\" must be fired AFTER ROW for INSERT or UPDATE", "ri_check")));
	ri_init();
	fk_rel = trigdata->tg_relation;

	/*
	 * Anyone can attach this function to a table of theirs by hand; what
	 * follows takes a heap (a foreign table has no table access method).
	 */
	if (fk_rel->rd_rel->relkind != RELKIND_RELATION)
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("\"%s\" is not an ordinary table", RelationGetRelationName(fk_rel)),
				 errhint("Use objects.reference() to create checked references.")));
	if (trigdata->tg_trigger->tgnattr == 1)
		attno = trigdata->tg_trigger->tgattr[0];
	else
	{
		/*
		 * The recheck trigger: AFTER UPDATE WHEN (OLD.col IS DISTINCT FROM
		 * NEW.col), without a column list.  It exists for updates that
		 * change the column without naming it (a BEFORE trigger assigning
		 * to NEW.col), which an UPDATE OF col trigger never sees.  When the
		 * column was named too, the reference is checked twice: whether the
		 * other trigger has seen the event cannot be told for certain here.
		 */
		attno = (trigdata->tg_trigger->tgnattr == 0 &&
				 TRIGGER_FIRED_BY_UPDATE(trigdata->tg_event)) ?
			ri_when_column(fcinfo, trigdata->tg_trigger) : 0;
		if (attno <= 0 || attno > RelationGetDescr(fk_rel)->natts)
			ereport(ERROR,
					(errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
					 errmsg("trigger \"%s\" does not identify a reference column",
							trigdata->tg_trigger->tgname),
					 errhint("Use objects.reference() to create checked references.")));
	}
	newslot = TRIGGER_FIRED_BY_UPDATE(trigdata->tg_event) ?
		trigdata->tg_newslot : trigdata->tg_trigslot;

	if (TupleDescAttr(RelationGetDescr(fk_rel), attno - 1)->atttypid != objects_ref_type_oid())
		ereport(ERROR,
				(errcode(ERRCODE_DATATYPE_MISMATCH),
				 errmsg("column \"%s\" of table \"%s\" is not of type ref",
						NameStr(TupleDescAttr(RelationGetDescr(fk_rel), attno - 1)->attname),
						RelationGetRelationName(fk_rel))));

	value = slot_getattr(newslot, attno, &isnull);
	if (isnull)
		return PointerGetDatum(NULL);
	ref = DatumGetObjRefP(value);

	/* nothing to check if this transaction has since taken it back */
	if (!row_still_has_ref(fk_rel, newslot, attno, ref))
		return PointerGetDatum(NULL);

	if (TRIGGER_FIRED_BY_UPDATE(trigdata->tg_event))
	{
		TupleTableSlot *oldslot = trigdata->tg_trigslot;
		bool		oldnull;
		Datum		oldvalue = slot_getattr(oldslot, attno, &oldnull);

		if (!oldnull && objref_cmp(DatumGetObjRefP(oldvalue), ref) == 0)
		{
			/*
			 * Unchanged reference: already checked, unless the old row was
			 * created by this transaction, whose own (possibly deferred)
			 * check may have been skipped by the test above.
			 */
			Datum		xmin = slot_getsysattr(oldslot, MinTransactionIdAttributeNumber,
											   &oldnull);

			if (!TransactionIdIsCurrentTransactionId(DatumGetTransactionId(xmin)))
				return PointerGetDatum(NULL);
		}
	}

	target = NULL;
	if (OidIsValid(ref->relid) && get_rel_relkind(ref->relid) == RELKIND_RELATION)
	{
		Oid			target_owner;

		/*
		 * A reference can name any table.  No lock on one the owner may not
		 * reference; the test is repeated below, under the lock.
		 */
		if (rel_owner_if_exists(ref->relid, &target_owner) &&
			fk_rel->rd_rel->relowner != target_owner &&
			!ri_may_reference(RelationGetRelid(fk_rel), fk_rel->rd_rel->relowner,
							  objects_column_scope(RelationGetRelid(fk_rel), attno),
							  ref->relid))
		{
			char	   *name = get_rel_name(ref->relid);

			if (name != NULL)
				aclcheck_error(ACLCHECK_NO_PRIV, OBJECT_TABLE, name);
		}
		target = try_table_open(ref->relid, RowShareLock);
	}
	if (target != NULL)
		info = objects_class_info(target);

	/*
	 * Referencing someone else's objects takes the REFERENCES privilege, as
	 * with foreign keys: a reference blocks their deletion, and the check
	 * below reveals whether an object exists.  The privilege may be held on
	 * the table itself or on the class the column is scoped to.
	 */
	if (target != NULL && fk_rel->rd_rel->relowner != target->rd_rel->relowner &&
		!ri_may_reference(RelationGetRelid(fk_rel), fk_rel->rd_rel->relowner,
						  objects_column_scope(RelationGetRelid(fk_rel), attno),
						  ref->relid))
		aclcheck_error(ACLCHECK_NO_PRIV, OBJECT_TABLE, RelationGetRelationName(target));

	if (info != NULL && info->self_attno != 0)
	{
		if (ri_pin_table(ref->relid, info->self_attno, RowShareLock))
		{
			SPI_connect();
			nfound = ri_execute(ref->relid, info->self_attno, RIQ_LOCK_TARGET,
								value, false, SPI_OK_SELECT, 1);
			if (SPI_finish() != SPI_OK_FINISH)
				elog(ERROR, "SPI_finish failed");
		}
	}
	if (target != NULL)
		table_close(target, NoLock);

	if (nfound == 0)
		ereport(ERROR,
				(errcode(ERRCODE_FOREIGN_KEY_VIOLATION),
				 errmsg("insert or update on table \"%s\" violates checked reference \"%s\"",
						RelationGetRelationName(fk_rel),
						NameStr(TupleDescAttr(RelationGetDescr(fk_rel), attno - 1)->attname)),
				 errdetail("Object %s does not exist.", ref_to_cstring(value)),
				 errtablecol(fk_rel, attno)));

	return PointerGetDatum(NULL);
}

/* ---- the referrer cache ---- */

typedef struct FindScopeContext
{
	Oid			funcid;
	AttrNumber	attno;
	Oid			scope;
} FindScopeContext;

/*
 * Is the expression exactly is_of(<the column>, <constant class>)?  Nothing
 * looser counts: is_of(...) OR true would name a scope without enforcing it,
 * and the scope is trusted when deciding who may reference what.
 */
static bool
find_scope(Node *node, FindScopeContext *cxt)
{
	if (node != NULL && IsA(node, FuncExpr))
	{
		FuncExpr   *fe = (FuncExpr *) node;

		if (fe->funcid == cxt->funcid && list_length(fe->args) == 2)
		{
			Node	   *a1 = (Node *) linitial(fe->args);
			Node	   *a2 = (Node *) lsecond(fe->args);

			if (IsA(a1, Var) && ((Var *) a1)->varattno == cxt->attno &&
				IsA(a2, Const) && !((Const *) a2)->constisnull)
			{
				cxt->scope = DatumGetObjectId(((Const *) a2)->constvalue);
				return true;
			}
		}
	}
	return false;
}

/*
 * The scope of a reference column: the class named by its is_of() CHECK
 * constraint - validated and enforced - or InvalidOid.  Reads pg_constraint without locking the table.
 */
Oid
objects_column_scope(Oid relid, AttrNumber attno)
{
	Oid			funcid = objects_is_of_func_oid();
	Relation	conrel;
	SysScanDesc scan;
	ScanKeyData key;
	HeapTuple	tup;
	Oid			scope = InvalidOid;

	if (!OidIsValid(funcid))
		return InvalidOid;

	conrel = table_open(ConstraintRelationId, AccessShareLock);
	ScanKeyInit(&key, Anum_pg_constraint_conrelid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(relid));
	scan = systable_beginscan(conrel, ConstraintRelidTypidNameIndexId, true,
							  NULL, 1, &key);
	while (HeapTupleIsValid(tup = systable_getnext(scan)))
	{
		Form_pg_constraint con = (Form_pg_constraint) GETSTRUCT(tup);
		Datum		conbin;
		bool		isnull;
		FindScopeContext cxt = {funcid, attno, InvalidOid};

		if (con->contype != CONSTRAINT_CHECK || !con->convalidated)
			continue;
#if PG_VERSION_NUM >= 180000
		if (!con->conenforced)
			continue;
#endif
		conbin = heap_getattr(tup, Anum_pg_constraint_conbin,
							  RelationGetDescr(conrel), &isnull);
		if (isnull)
			continue;
		if (find_scope(stringToNode(TextDatumGetCString(conbin)), &cxt))
		{
			scope = cxt.scope;
			break;
		}
	}
	systable_endscan(scan);
	table_close(conrel, AccessShareLock);
	return scope;
}

/*
 * All checked reference columns of the database, as a palloc'd array (never
 * NULL).  Answered from the cache when it is valid.  A scan that raced with
 * an invalidation is still a consistent reading of the catalogs, so it is
 * returned too, just not cached; there is deliberately no retry loop, which
 * would never end when every catalog access invalidates
 * (debug_discard_caches).
 */
static Referrer *
get_referrers(int *count)
{
	List	   *qname = list_make2(makeString(OBJECTS_SCHEMA), makeString("ri_check"));
	Oid			checkfn;
	uint64		start;
	Referrer   *list;
	int			n = 0;
	int			allocated = 16;

	if (referrers_valid)
	{
		list = (Referrer *) palloc(sizeof(Referrer) * Max(nreferrers, 1));
		if (nreferrers > 0)
			memcpy(list, referrers, sizeof(Referrer) * nreferrers);
		*count = nreferrers;
		return list;
	}

	checkfn = LookupFuncName(qname, 0, NULL, true);
	start = ri_inval_counter;
	list = (Referrer *) palloc(sizeof(Referrer) * allocated);

	if (OidIsValid(checkfn))
	{
		Relation	trigrel = table_open(TriggerRelationId, AccessShareLock);
		SysScanDesc scan = systable_beginscan(trigrel, InvalidOid, false, NULL, 0, NULL);
		HeapTuple	tup;

		while (HeapTupleIsValid(tup = systable_getnext(scan)))
		{
			Form_pg_trigger trg = (Form_pg_trigger) GETSTRUCT(tup);
			Datum		args;
			bool		isnull;
			char		action = RI_ACTION_RESTRICT;

			if (trg->tgfoid != checkfn || trg->tgenabled == TRIGGER_DISABLED ||
				trg->tgattr.dim1 != 1)
				continue;
			/* one made by hand, in another shape, declares nothing */
			if (!TRIGGER_FOR_ROW(trg->tgtype) || !TRIGGER_FOR_AFTER(trg->tgtype) ||
				!(TRIGGER_FOR_INSERT(trg->tgtype) || TRIGGER_FOR_UPDATE(trg->tgtype)))
				continue;

			args = fastgetattr(tup, Anum_pg_trigger_tgargs,
							   RelationGetDescr(trigrel), &isnull);
			if (!isnull && trg->tgnargs >= 1)
			{
				bytea	   *b = DatumGetByteaPP(args);
				const char *arg = VARDATA_ANY(b);

				if (strncmp(arg, "cascade", VARSIZE_ANY_EXHDR(b)) == 0)
					action = RI_ACTION_CASCADE;
				else if (strncmp(arg, "set null", VARSIZE_ANY_EXHDR(b)) == 0)
					action = RI_ACTION_SETNULL;
			}

			if (n >= allocated)
			{
				allocated *= 2;
				list = repalloc(list, sizeof(Referrer) * allocated);
			}
			list[n].relid = trg->tgrelid;
			list[n].attno = trg->tgattr.values[0];
			list[n].action = action;
			list[n].scope = InvalidOid;
			n++;
		}
		systable_endscan(scan);
		table_close(trigrel, AccessShareLock);

		for (int i = 0; i < n; i++)
			list[i].scope = objects_column_scope(list[i].relid, list[i].attno);
	}

	ri_sweep_plans();
	if (start == ri_inval_counter)
	{
		if (referrers != NULL)
			pfree(referrers);
		referrers = NULL;
		if (n > 0)
		{
			referrers = MemoryContextAlloc(CacheMemoryContext, sizeof(Referrer) * n);
			memcpy(referrers, list, sizeof(Referrer) * n);
		}
		nreferrers = n;
		referrers_valid = true;
	}
	*count = n;
	return list;
}

/*
 * Is a referrer read from the list when ri_inval_counter was "seen" still
 * declared that way?  To be asked once its table is pinned: waiting for that
 * lock may have let unreference() commit, and the lock itself has absorbed
 * the invalidation that tells us.  From here on the declaration cannot
 * change, as changing it takes a lock that conflicts with ours.
 *
 * Returns false if the column is no longer a checked reference.  A
 * declaration that came back different cannot be acted on half-way (the
 * acting and the checking trigger each saw their own reading), so that is a
 * serialization failure.
 */
static bool
ri_referrer_current(const Referrer *r, uint64 seen)
{
	Referrer   *now;
	int			nnow;
	bool		current = false;

	if (seen == ri_inval_counter)
		return true;
	now = get_referrers(&nnow);
	for (int i = 0; i < nnow; i++)
	{
		if (now[i].relid != r->relid || now[i].attno != r->attno)
			continue;
		if (now[i].action != r->action || now[i].scope != r->scope)
			ereport(ERROR,
					(errcode(ERRCODE_T_R_SERIALIZATION_FAILURE),
					 errmsg("could not serialize access due to a concurrent change of checked reference \"%s\" on table \"%s\"",
							get_attname(r->relid, r->attno, false),
							get_rel_name(r->relid)),
					 errhint("The transaction might succeed if retried.")));
		current = true;
		break;
	}
	pfree(now);
	return current;
}

/*
 * Apply the ON DELETE actions of the given referrers to every reference in
 * [lo, hi], which is all the objects of one table: it is being truncated
 * (pk_rel is given) or has been dropped.  Must run inside an SPI context.
 *
 * A referrer emptied or dropped by the same command holds nothing by now, so
 * TRUNCATE a, b and DROP TABLE a, b work as they do with foreign keys.
 *
 * Unlike in the row-level case, the triggers of the rows we touch are fired
 * before returning: these commands do not expect row events to be queued on
 * other tables, and would leave those tables open.
 */
static void
ri_apply_range(Referrer *mine, int nmine, uint64 seen, Datum lo, Datum hi,
			   const char *pk_name, Relation pk_rel)
{
	for (int i = 0; i < nmine; i++)
	{
		Referrer   *r = &mine[i];

		/* the referencing table may be gone */
		if (!ri_pin_table(r->relid, r->attno,
						  (r->action == RI_ACTION_CASCADE || r->action == RI_ACTION_SETNULL) ?
						  RowExclusiveLock : RowShareLock))
			continue;
		if (!ri_referrer_current(r, seen))
			continue;

		switch (r->action)
		{
			case RI_ACTION_CASCADE:
				(void) ri_execute2(r->relid, r->attno, RIQ_CASCADE_CLASS, lo, hi,
								   true, true, SPI_OK_DELETE, 0);
				ri_verify_action(r, RIQ_REMAINS_OF_CLASS, lo, hi, pk_name);
				break;
			case RI_ACTION_SETNULL:
				(void) ri_execute2(r->relid, r->attno, RIQ_SETNULL_CLASS, lo, hi,
								   true, true, SPI_OK_UPDATE, 0);
				ri_verify_action(r, RIQ_REMAINS_OF_CLASS, lo, hi, pk_name);
				break;
			default:
				if (ri_execute2(r->relid, r->attno, RIQ_FIND_REFERRER_OF_CLASS, lo, hi,
								true, true, SPI_OK_SELECT, 1) > 0)
					ereport(ERROR,
							(errcode(ERRCODE_FOREIGN_KEY_VIOLATION),
							 errmsg("%s table \"%s\" violates checked reference \"%s\" on table \"%s\"",
									pk_rel != NULL ? "truncate on" : "dropping",
									pk_name,
									get_attname(r->relid, r->attno, false),
									get_rel_name(r->relid)),
							 errdetail("Objects of \"%s\" are still referenced from table \"%s\".",
									   pk_name, get_rel_name(r->relid)),
							 pk_rel != NULL ?
							 errhint("Truncate table \"%s\" at the same time.",
									 get_rel_name(r->relid)) :
							 errhint("Remove the references, or drop table \"%s\" at the same time.",
									 get_rel_name(r->relid))));
				break;
		}
	}
}

static void
ri_class_range(Oid relid, Datum *lo, Datum *hi)
{
	ObjRef	   *l = (ObjRef *) palloc(sizeof(ObjRef));
	ObjRef	   *h = (ObjRef *) palloc(sizeof(ObjRef));

	objref_set(l, relid, PG_INT64_MIN);
	objref_set(h, relid, PG_INT64_MAX);
	*lo = PointerGetDatum(l);
	*hi = PointerGetDatum(h);
}

/* ---- ri_guard: the referenced side ---- */

Datum
objects_ri_guard(PG_FUNCTION_ARGS)
{
	TriggerData *trigdata = (TriggerData *) fcinfo->context;
	Relation	pk_rel;
	ClassInfo  *info;
	TupleTableSlot *oldslot;
	Datum		value;
	Datum		value_hi = (Datum) 0;
	bool		isnull;
	bool		is_update;
	bool		is_truncate;
	bool		acting;
	bool		act_trigger_enabled = false;
	uint64		seen;
	Referrer   *all;
	Referrer   *mine;
	int			nall;
	int			nmine = 0;

	if (!CALLED_AS_TRIGGER(fcinfo))
		ereport(ERROR,
				(errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
				 errmsg("function \"%s\" was not called by trigger manager", "ri_guard")));
	is_truncate = TRIGGER_FIRED_BY_TRUNCATE(trigdata->tg_event);
	if (!TRIGGER_FIRED_AFTER(trigdata->tg_event) ||
		(is_truncate ? TRIGGER_FIRED_FOR_ROW(trigdata->tg_event) :
		 (!TRIGGER_FIRED_FOR_ROW(trigdata->tg_event) ||
		  (!TRIGGER_FIRED_BY_DELETE(trigdata->tg_event) &&
		   !TRIGGER_FIRED_BY_UPDATE(trigdata->tg_event)))))
		ereport(ERROR,
				(errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
				 errmsg("function \"%s\" must be fired AFTER ROW for DELETE or UPDATE, or AFTER TRUNCATE", "ri_guard")));

	/*
	 * Row events reach us through two kinds of trigger.  The deferrable
	 * constraint triggers only verify that nothing restricts the change, so
	 * that SET CONSTRAINTS can postpone that check to commit.  The plain
	 * trigger objects_ref_guard_act, which passes 'act', carries out CASCADE
	 * and SET NULL at once, as foreign keys do: actions are never deferred
	 * (and could not be - the rows they touch queue trigger events of their
	 * own, which needs a running statement).
	 */
	acting = (trigdata->tg_trigger->tgnargs > 0 &&
			  strcmp(trigdata->tg_trigger->tgargs[0], "act") == 0);
	if (acting && (is_truncate || !TRIGGER_FIRED_BY_DELETE(trigdata->tg_event)))
		ereport(ERROR,
				(errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
				 errmsg("function \"%s\" with argument 'act' must be fired AFTER ROW for DELETE", "ri_guard")));

	ri_init();
	pk_rel = trigdata->tg_relation;
	/* attached by hand to something that cannot be a class */
	if (pk_rel->rd_rel->relkind != RELKIND_RELATION)
		return PointerGetDatum(NULL);
	is_update = TRIGGER_FIRED_BY_UPDATE(trigdata->tg_event);
	oldslot = trigdata->tg_trigslot;

	info = objects_class_info(pk_rel);
	if (info->self_attno == 0)
		return PointerGetDatum(NULL);

	if (is_truncate)
	{
		/* every object of this table is gone: [table:min, table:max] */
		ri_class_range(RelationGetRelid(pk_rel), &value, &value_hi);
	}
	else
	{
		value = slot_getattr(oldslot, info->self_attno, &isnull);
		if (isnull)
			return PointerGetDatum(NULL);
	}
	if (is_update)
	{
		bool		newnull;
		Datum		newvalue = slot_getattr(trigdata->tg_newslot, info->self_attno, &newnull);

		/* the identity did not change, so no reference is affected */
		if (!newnull && objref_cmp(DatumGetObjRefP(value), DatumGetObjRefP(newvalue)) == 0)
			return PointerGetDatum(NULL);
	}

	/*
	 * The referrers that concern this class.  Tables of other owners count
	 * only if they are allowed to reference it.
	 *
	 * The list must be as of now: this command may have waited for a row
	 * lock (which absorbs no invalidations) held by a transaction that made
	 * a new referrer, such as a child of a referencing table, and put the
	 * reference there that made us wait.
	 */
	AcceptInvalidationMessages();
	seen = ri_inval_counter;
	all = get_referrers(&nall);
	for (int i = 0; i < nall; i++)
	{
		Referrer   *r = &all[i];
		HeapTuple	tup;
		Oid			owner;

		if (OidIsValid(r->scope) &&
			!objects_is_subclass(RelationGetRelid(pk_rel), r->scope))
			continue;
		tup = SearchSysCache1(RELOID, ObjectIdGetDatum(r->relid));
		if (!HeapTupleIsValid(tup))
			continue;
		owner = ((Form_pg_class) GETSTRUCT(tup))->relowner;
		ReleaseSysCache(tup);
		if (owner != pk_rel->rd_rel->relowner &&
			!ri_may_reference(r->relid, owner, r->scope, RelationGetRelid(pk_rel)))
			continue;
		all[nmine++] = *r;
	}
	if (nmine == 0)
		return PointerGetDatum(NULL);
	mine = all;

	if (!acting && pk_rel->trigdesc != NULL)
	{
		for (int i = 0; i < pk_rel->trigdesc->numtriggers; i++)
		{
			Trigger    *trigger = &pk_rel->trigdesc->triggers[i];

			bool		fires;

			/* the rule of trigger.c's TriggerEnabled() */
			if (SessionReplicationRole == SESSION_REPLICATION_ROLE_REPLICA)
				fires = (trigger->tgenabled == TRIGGER_FIRES_ON_REPLICA ||
						 trigger->tgenabled == TRIGGER_FIRES_ALWAYS);
			else
				fires = (trigger->tgenabled == TRIGGER_FIRES_ON_ORIGIN ||
						 trigger->tgenabled == TRIGGER_FIRES_ALWAYS);

			/* recognized by what it does, not by a name that can change */
			if (fires &&
				trigger->tgfoid == trigdata->tg_trigger->tgfoid &&
				TRIGGER_FOR_ROW(trigger->tgtype) &&
				TRIGGER_FOR_AFTER(trigger->tgtype) &&
				TRIGGER_FOR_DELETE(trigger->tgtype) &&
				trigger->tgqual == NULL &&
				trigger->tgnargs > 0 &&
				strcmp(trigger->tgargs[0], "act") == 0)
				act_trigger_enabled = true;
		}
	}

	SPI_connect();
	if (is_truncate)
		ri_apply_range(mine, nmine, seen, value, value_hi,
					   RelationGetRelationName(pk_rel), pk_rel);
	else
		for (int i = 0; i < nmine; i++)
		{
			Referrer   *r = &mine[i];
			char		action = is_update ? RI_ACTION_RESTRICT : r->action;
			bool		has_action;

			/* the referencing table may have been dropped meanwhile */
			if (get_rel_relkind(r->relid) != RELKIND_RELATION)
				continue;

			/*
			 * Each kind of trigger does its own half.  Should the acting
			 * trigger be missing or disabled, nobody would carry out the
			 * action and the reference would be left dangling: then the
			 * checking half refuses the delete instead.
			 */
			if (!acting && !act_trigger_enabled &&
				(action == RI_ACTION_CASCADE || action == RI_ACTION_SETNULL))
				action = RI_ACTION_RESTRICT;
			has_action = (action == RI_ACTION_CASCADE || action == RI_ACTION_SETNULL);

			/*
			 * ... or be dropped or renamed right now.  The table is pinned,
			 * and the declaration confirmed, also if it turns out to be the
			 * other half's: from here on it cannot change until we are done,
			 * so that both halves go by the same declaration.  If it could,
			 * each might leave the reference to the other.
			 */
			if (!ri_pin_table(r->relid, r->attno,
							  acting && has_action ? RowExclusiveLock : RowShareLock))
				continue;
			if (!ri_referrer_current(r, seen))
				continue;
			if (acting != has_action)
				continue;

			switch (action)
			{
				case RI_ACTION_CASCADE:
					(void) ri_execute(r->relid, r->attno, RIQ_CASCADE, value,
									  true, SPI_OK_DELETE, 0);
					ri_verify_action(r, RIQ_REMAINS, value, (Datum) 0,
									 RelationGetRelationName(pk_rel));
					break;
				case RI_ACTION_SETNULL:
					(void) ri_execute(r->relid, r->attno, RIQ_SETNULL, value,
									  true, SPI_OK_UPDATE, 0);
					ri_verify_action(r, RIQ_REMAINS, value, (Datum) 0,
									 RelationGetRelationName(pk_rel));
					break;
				default:
					if (ri_execute(r->relid, r->attno, RIQ_FIND_REFERRER, value,
								   true, SPI_OK_SELECT, 1) > 0)
						ereport(ERROR,
								(errcode(ERRCODE_FOREIGN_KEY_VIOLATION),
								 errmsg("update or delete on table \"%s\" violates checked reference \"%s\" on table \"%s\"",
										RelationGetRelationName(pk_rel),
										get_attname(r->relid, r->attno, false),
										get_rel_name(r->relid)),
								 errdetail("Object %s is still referenced from table \"%s\".",
										   ref_to_cstring(value), get_rel_name(r->relid)),
								 errtable(pk_rel)));
					break;
			}
		}
	if (SPI_finish() != SPI_OK_FINISH)
		elog(ERROR, "SPI_finish failed");

	return PointerGetDatum(NULL);
}

/*
 * ri_dropped(oid, name): a table that held objects has been dropped.  Apply
 * the ON DELETE actions of every checked reference column to the references
 * it leaves behind, as TRUNCATE would have.  Called by the objects_dropped
 * event trigger.  Harmless to call by hand: it refuses unless the table
 * really is gone, and then such references dangle by definition.
 */
PG_FUNCTION_INFO_V1(objects_ri_dropped);
Datum
objects_ri_dropped(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OID(0);
	char	   *name = NameStr(*PG_GETARG_NAME(1));
	Referrer   *all;
	int			nall;
	uint64		seen;
	int			nmine = 0;
	Datum		lo;
	Datum		hi;
	List	   *superclasses;

	if (!OidIsValid(relid) || SearchSysCacheExists1(RELOID, ObjectIdGetDatum(relid)))
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 OidIsValid(relid) ?
				 errmsg("table \"%s\" has not been dropped", get_rel_name(relid)) :
				 errmsg("no dropped table given")));

	ri_init();
	/* as of now; see objects_ri_guard() */
	AcceptInvalidationMessages();
	seen = ri_inval_counter;
	all = get_referrers(&nall);

	/*
	 * Whose references count?  The table is gone, but what it inherited from
	 * can still be found out.  A column with a scope can only hold what its
	 * CHECK constraint let in, objects of that class and those below, and if
	 * it is someone else's class the owner needs REFERENCES on it.  Tables of
	 * others that have nothing to do with it are not touched: to lock or
	 * query them could fail, or wait, at their owners' pleasure.  A column
	 * without a scope does not count.  That is the case when the class the
	 * column was scoped to has itself just been dropped WITH CASCADE, which
	 * removes the scope the way it would remove a foreign key and leaves
	 * the references dangling; without CASCADE such a drop is refused by
	 * the scope constraint's dependency on the class.
	 */
	superclasses = objects_former_superclasses(relid);
	for (int i = 0; i < nall; i++)
	{
		Referrer   *r = &all[i];
		HeapTuple	tup = SearchSysCache1(RELOID, ObjectIdGetDatum(r->relid));
		Oid			owner;
		Oid			scope_owner;
		bool		counts;

		if (!HeapTupleIsValid(tup))
			continue;
		owner = ((Form_pg_class) GETSTRUCT(tup))->relowner;
		ReleaseSysCache(tup);
		if (!OidIsValid(r->scope) || !list_member_oid(superclasses, r->scope))
			counts = false;
		else if (!rel_owner_if_exists(r->scope, &scope_owner))
			counts = false;
		else
		{
			bool		missing = false;

			counts = (owner == scope_owner ||
					  (pg_class_aclcheck_ext(r->scope, owner, ACL_REFERENCES, &missing) == ACLCHECK_OK &&
					   !missing));
		}
		if (counts)
			all[nmine++] = *r;
	}
	nall = nmine;
	if (nall > 0)
	{
		ri_class_range(relid, &lo, &hi);
		SPI_connect();
		ri_apply_range(all, nall, seen, lo, hi, name, NULL);
		if (SPI_finish() != SPI_OK_FINISH)
			elog(ERROR, "SPI_finish failed");
	}
	PG_RETURN_VOID();
}

/*
 * constraint_scope(constraint oid, attnum) -> regclass: the class a CHECK
 * constraint scopes the column to, if that is what the constraint is (by the
 * test objects_column_scope() applies, valid or not); else NULL.
 */
Datum
objects_constraint_scope(PG_FUNCTION_ARGS)
{
	Oid			conoid = PG_GETARG_OID(0);
	FindScopeContext cxt = {objects_is_of_func_oid(), PG_GETARG_INT16(1), InvalidOid};
	HeapTuple	tup;
	Datum		conbin;
	bool		isnull;
	bool		found = false;

	if (!OidIsValid(cxt.funcid))
		PG_RETURN_NULL();
	tup = SearchSysCache1(CONSTROID, ObjectIdGetDatum(conoid));
	if (!HeapTupleIsValid(tup))
		PG_RETURN_NULL();
	if (((Form_pg_constraint) GETSTRUCT(tup))->contype == CONSTRAINT_CHECK)
	{
		conbin = SysCacheGetAttr(CONSTROID, tup, Anum_pg_constraint_conbin, &isnull);
		if (!isnull)
			found = find_scope(stringToNode(TextDatumGetCString(conbin)), &cxt);
	}
	ReleaseSysCache(tup);
	if (!found || !OidIsValid(cxt.scope))
		PG_RETURN_NULL();
	PG_RETURN_OID(cxt.scope);
}

/* column_scope(regclass, name) -> regclass */
Datum
objects_column_scope_sql(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OID(0);
	AttrNumber	attno = get_attnum(relid, NameStr(*PG_GETARG_NAME(1)));
	Oid			scope;

	if (attno == InvalidAttrNumber)
		PG_RETURN_NULL();
	scope = objects_column_scope(relid, attno);
	if (!OidIsValid(scope))
		PG_RETURN_NULL();
	PG_RETURN_OID(scope);
}

/* "must be owner", for a table that is not locked and may be gone by now */
static void
not_owner_error(Oid relid)
{
	char	   *name = get_rel_name(relid);

	if (name != NULL)
		aclcheck_error(ACLCHECK_NOT_OWNER, OBJECT_TABLE, name);
	ereport(ERROR,
			(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
			 errmsg("must be owner of the table with OID %u", relid)));
}

/*
 * Error context for the statements that write a key registry as its owner
 * in a security-restricted context.  PostgreSQL refuses some things there
 * that are legitimate on a registry, a foreign key in deferred mode above
 * all, and its message does not say what to do.
 */
static void
registry_write_error_callback(void *arg)
{
	if (geterrcode() == ERRCODE_INSUFFICIENT_PRIVILEGE)
		errcontext("writing key registry \"%s\" as its owner, in a security-restricted operation "
				   "(if a deferred foreign key or trigger on the registry is the cause, make it immediate first: "
				   "SET CONSTRAINTS ALL IMMEDIATE)", (const char *) arg);
	else
		errcontext("writing key registry \"%s\" as its owner", (const char *) arg);
}

/*
 * purge_holder(registry regclass, tbl oid): forget the hierarchy keys that a
 * dropped table held in one key registry.  The DELETE runs as the registry's
 * owner, like our other maintenance queries: whoever drops the table need
 * not have rights on the registry, and the registry's own triggers must not
 * run with the dropping user's rights.  Refuses unless the table is gone.
 */
PG_FUNCTION_INFO_V1(objects_purge_holder);
Datum
objects_purge_holder(PG_FUNCTION_ARGS)
{
	Oid			reg = PG_GETARG_OID(0);
	Oid			relid = PG_GETARG_OID(1);
	HeapTuple	tup;
	Form_pg_class form;
	StringInfoData sql;
	Oid			owner;
	Oid			save_userid;
	int			save_sec_context;
	int			nestlevel;
	AttrNumber	attno;
	char	   *regname;
	ErrorContextCallback errcallback;

	if (!OidIsValid(relid) || SearchSysCacheExists1(RELOID, ObjectIdGetDatum(relid)))
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 OidIsValid(relid) ?
				 errmsg("table \"%s\" has not been dropped", get_rel_name(relid)) :
				 errmsg("no dropped table given")));

	/* no lock for someone who has no business with the table (again below) */
	if (rel_owner_if_exists(reg, &owner) && !has_privs_of_role(GetUserId(), owner))
		not_owner_error(reg);

	/*
	 * By OID, with the lock the DELETE takes anyway, before the name is read
	 * that the DELETE is built from: it is this table's name from here on.
	 */
	LockRelationOid(reg, RowExclusiveLock);
	tup = SearchSysCache1(RELOID, ObjectIdGetDatum(reg));
	if (!HeapTupleIsValid(tup))
	{
		UnlockRelationOid(reg, RowExclusiveLock);
		PG_RETURN_VOID();
	}
	form = (Form_pg_class) GETSTRUCT(tup);
	owner = form->relowner;
	attno = get_attnum(reg, "holder");
	if (form->relkind != RELKIND_RELATION || attno == InvalidAttrNumber ||
		get_atttype(reg, attno) != REGCLASSOID)
	{
		ReleaseSysCache(tup);
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("\"%s\" is not a key registry", get_rel_name(reg))));
	}
	{
		char	   *comment = GetComment(reg, RelationRelationId, 0);

		if (comment == NULL || strncmp(comment, "pg_objects key registry:", 24) != 0)
		{
			ReleaseSysCache(tup);
			ereport(ERROR,
					(errcode(ERRCODE_WRONG_OBJECT_TYPE),
					 errmsg("\"%s\" is not a key registry", get_rel_name(reg))));
		}
	}
	/* called by hand: only by someone who could delete from it anyway */
	if (!has_privs_of_role(GetUserId(), owner))
	{
		ReleaseSysCache(tup);
		aclcheck_error(ACLCHECK_NOT_OWNER, OBJECT_TABLE, get_rel_name(reg));
	}
	regname = pstrdup(NameStr(form->relname));
	initStringInfo(&sql);
	appendStringInfo(&sql, "DELETE FROM ONLY %s WHERE holder OPERATOR(pg_catalog.=) '%u'::pg_catalog.oid",
					 quote_qualified_identifier(get_namespace_name(form->relnamespace),
												NameStr(form->relname)),
					 relid);
	ReleaseSysCache(tup);

	/*
	 * The registry's triggers are its owner's code, running inside someone
	 * else's DROP: confine it as VACUUM and REINDEX confine index functions.
	 */
	SPI_connect();
	GetUserIdAndSecContext(&save_userid, &save_sec_context);
	SetUserIdAndSecContext(owner,
						   save_sec_context | SECURITY_RESTRICTED_OPERATION |
						   SECURITY_NOFORCE_RLS);
	nestlevel = NewGUCNestLevel();
	errcallback.callback = registry_write_error_callback;
	errcallback.arg = regname;
	errcallback.previous = error_context_stack;
	error_context_stack = &errcallback;
	if (SPI_execute(sql.data, false, 0) != SPI_OK_DELETE)
		elog(ERROR, "could not purge keys from registry %u", reg);
	error_context_stack = errcallback.previous;
	AtEOXact_GUC(false, nestlevel);
	SetUserIdAndSecContext(save_userid, save_sec_context);
	if (SPI_finish() != SPI_OK_FINISH)
		elog(ERROR, "SPI_finish failed");
	PG_RETURN_VOID();
}

/*
 * The condition under which a registry row k and a table row t carry the
 * same key: the registry's primary key columns, compared with the very
 * operators its index uses, schema-qualified.  Also counts the columns.
 */
static char *
registry_key_match(Relation regrel, int *nkeys)
{
#if PG_VERSION_NUM >= 180000
	Oid			pkoid = RelationGetPrimaryKeyIndex(regrel, true);
#else
	Oid			pkoid = RelationGetPrimaryKeyIndex(regrel);
#endif
	Relation	idx;
	StringInfoData buf;
	int			n;

	/* before PostgreSQL 18 a deferrable primary key is reported as none */
	if (!OidIsValid(pkoid))
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("key registry \"%s\" has no valid, non-deferrable primary key",
						RelationGetRelationName(regrel))));
	idx = index_open(pkoid, AccessShareLock);

	/*
	 * A deferrable key would let the INSERT below pass where a live holder
	 * has the key already, to fail only at commit and outside our context.
	 */
	if (!idx->rd_index->indisunique || !idx->rd_index->indisvalid ||
		!idx->rd_index->indimmediate)
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("key registry \"%s\" has no valid, non-deferrable primary key",
						RelationGetRelationName(regrel))));
	/* strategy numbers mean what they mean below in a btree only */
	if (idx->rd_rel->relam != BTREE_AM_OID)
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("the primary key of key registry \"%s\" is not a btree index",
						RelationGetRelationName(regrel))));
	n = IndexRelationGetNumberOfKeyAttributes(idx);
	initStringInfo(&buf);
	for (int i = 0; i < n; i++)
	{
		AttrNumber	attno = idx->rd_index->indkey.values[i];
		Oid			intype = idx->rd_opcintype[i];
		Oid			eq = get_opfamily_member(idx->rd_opfamily[i], intype, intype,
											 BTEqualStrategyNumber);
		HeapTuple	optup;
		char	   *opname;
		char	   *opnsp;
		const char *col;

		if (attno <= 0 || !OidIsValid(eq) ||
			strcmp(NameStr(TupleDescAttr(RelationGetDescr(regrel), attno - 1)->attname), "holder") == 0)
			ereport(ERROR,
					(errcode(ERRCODE_WRONG_OBJECT_TYPE),
					 errmsg("cannot find the equality operators for the key of \"%s\"",
							RelationGetRelationName(regrel))));
		optup = SearchSysCache1(OPEROID, ObjectIdGetDatum(eq));
		if (!HeapTupleIsValid(optup))
			elog(ERROR, "cache lookup failed for operator %u", eq);
		opname = pstrdup(NameStr(((Form_pg_operator) GETSTRUCT(optup))->oprname));
		opnsp = get_namespace_name(((Form_pg_operator) GETSTRUCT(optup))->oprnamespace);
		ReleaseSysCache(optup);
		if (opnsp == NULL)
			elog(ERROR, "cache lookup failed for the schema of operator %u", eq);
		/* read last: the lookups above may rebuild the registry's descriptor */
		col = quote_identifier(NameStr(TupleDescAttr(RelationGetDescr(regrel), attno - 1)->attname));
		appendStringInfo(&buf, "%sk.%s OPERATOR(%s.%s) t.%s",
						 i > 0 ? " AND " : "", col, quote_identifier(opnsp), opname, col);
	}
	index_close(idx, AccessShareLock);
	*nkeys = n;
	return buf.data;
}

/*
 * register_holder(registry regclass, tbl regclass): bring the registry's
 * record of one table up to date with the rows the table holds.  For a
 * table that comes under a hierarchy key with rows in it (ALTER TABLE ...
 * INHERIT), or that had lost its key trigger for a while.
 *
 * Only the difference is written: keys the table no longer holds go, keys
 * it holds and the registry lacks come in, and a key that has not changed
 * is not touched, so that foreign keys on the registry see no more than
 * what really happened.  A key recorded for a table that no longer exists
 * gives way, as it does in the key's trigger.
 *
 * Table and registry must have the same owner, and the statements run as
 * that owner in a security-restricted context, as in purge_holder(): the
 * registry's triggers, rules, defaults and index expressions are its
 * owner's code, and whoever alters the table (a superuser, a member of the
 * owning role) must not lend it their rights.  As the owner, exempt from
 * row-level security, the statements also see every row of the table.
 */
PG_FUNCTION_INFO_V1(objects_register_holder);
Datum
objects_register_holder(PG_FUNCTION_ARGS)
{
	Oid			reg = PG_GETARG_OID(0);
	Oid			relid = PG_GETARG_OID(1);
	Relation	rel;
	Relation	regrel;
	TupleDesc	desc;
	Oid			owner;
	Oid			reg_owner;
	char	   *tblname;
	char	   *tbllit;
	char	   *regname;
	char	   *barename;
	char	   *comment;
	char	   *match;
	int			nkeys;
	int			ncols = 0;
	StringInfoData cols;
	StringInfoData tcols;
	StringInfoData del;
	StringInfoData dead;
	StringInfoData ins;
	StringInfoData cmp;
	bool		has_holder = false;
	bool		isnull;
	ErrorContextCallback errcallback;
	Oid			save_userid;
	int			save_sec_context;
	int			nestlevel;

	/*
	 * The statements below must see the rows the table holds now.  The
	 * event trigger refuses such transactions for the same reason.
	 */
	if (IsolationUsesXactSnapshot())
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("a key registry cannot be brought up to date in a REPEATABLE READ or SERIALIZABLE transaction")));

	/* no lock for someone who has no business with the tables (again below) */
	if (!rel_owner_if_exists(relid, &owner))
		ereport(ERROR,
				(errcode(ERRCODE_UNDEFINED_TABLE),
				 errmsg("table with OID %u does not exist", relid)));
	if (!has_privs_of_role(GetUserId(), owner))
		not_owner_error(relid);
	if (!rel_owner_if_exists(reg, &reg_owner))
		ereport(ERROR,
				(errcode(ERRCODE_UNDEFINED_TABLE),
				 errmsg("table with OID %u does not exist", reg)));
	if (!has_privs_of_role(GetUserId(), reg_owner))
		not_owner_error(reg);

	/*
	 * By OID, and before any name is read that the statements are built
	 * from.  The table: nothing may be written to it between the statements
	 * and the end of the transaction that is not also entered by its key
	 * trigger; the caller's ALTER TABLE holds more than this anyway.  Table
	 * first, then registry, as the key's trigger takes them.
	 */
	rel = table_open(relid, ShareRowExclusiveLock);
	regrel = table_open(reg, RowExclusiveLock);
	owner = rel->rd_rel->relowner;
	reg_owner = regrel->rd_rel->relowner;
	if (!has_privs_of_role(GetUserId(), owner))
		aclcheck_error(ACLCHECK_NOT_OWNER, OBJECT_TABLE, RelationGetRelationName(rel));
	if (rel->rd_rel->relkind != RELKIND_RELATION ||
		rel->rd_rel->relpersistence != RELPERSISTENCE_PERMANENT)
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("\"%s\" is not an ordinary permanent table",
						RelationGetRelationName(rel))));
	comment = GetComment(reg, RelationRelationId, 0);
	if (regrel->rd_rel->relkind != RELKIND_RELATION || comment == NULL ||
		strncmp(comment, "pg_objects key registry:", 24) != 0)
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("\"%s\" is not a key registry", RelationGetRelationName(regrel))));
	if (owner != reg_owner)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("table \"%s\" and key registry \"%s\" have different owners",
						RelationGetRelationName(rel), RelationGetRelationName(regrel))));

	/* everything below is copied out of the relation cache entries */
	match = registry_key_match(regrel, &nkeys);
	tblname = quote_qualified_identifier(get_namespace_name(RelationGetNamespace(rel)),
										 RelationGetRelationName(rel));
	regname = quote_qualified_identifier(get_namespace_name(RelationGetNamespace(regrel)),
										 RelationGetRelationName(regrel));
	barename = pstrdup(RelationGetRelationName(regrel));
	initStringInfo(&cols);
	initStringInfo(&tcols);
	desc = RelationGetDescr(regrel);
	for (int i = 0; i < desc->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(desc, i);

		if (att->attisdropped)
			continue;
		if (strcmp(NameStr(att->attname), "holder") == 0)
		{
			has_holder = (att->atttypid == REGCLASSOID);
			continue;
		}
		if (ncols++ > 0)
		{
			appendStringInfoString(&cols, ", ");
			appendStringInfoString(&tcols, ", ");
		}
		appendStringInfoString(&cols, quote_identifier(NameStr(att->attname)));
		appendStringInfo(&tcols, "t.%s", quote_identifier(NameStr(att->attname)));
	}
	/* the key is all of the registry's columns but the holder */
	if (!has_holder || ncols == 0 || ncols != nkeys)
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("\"%s\" is not a key registry", RelationGetRelationName(regrel))));

	/*
	 * The table by its name, which is its own while the lock is held, so
	 * that an error's context reads the same wherever it is raised.
	 */
	tbllit = quote_literal_cstr(tblname);
	initStringInfo(&del);
	appendStringInfo(&del,
					 "DELETE FROM ONLY %s k WHERE "
					 "k.holder OPERATOR(pg_catalog.=) %s::pg_catalog.regclass "
					 "AND NOT EXISTS (SELECT FROM ONLY %s t WHERE %s)",
					 regname, tbllit, tblname, match);
	/*
	 * ... and keys the table holds that are recorded for a table that no
	 * longer exists.  A statement of its own, so that each is a plain
	 * anti-join or semi-join for the planner.
	 */
	initStringInfo(&dead);
	appendStringInfo(&dead,
					 "DELETE FROM ONLY %s k WHERE "
					 "NOT EXISTS (SELECT FROM pg_catalog.pg_class c "
					 "WHERE c.oid OPERATOR(pg_catalog.=) k.holder::pg_catalog.oid) "
					 "AND EXISTS (SELECT FROM ONLY %s t WHERE %s)",
					 regname, tblname, match);
	/* a key with a NULL in it binds nothing, as in the key's trigger */
	initStringInfo(&ins);
	appendStringInfo(&ins,
					 "INSERT INTO %s (%s, holder) SELECT %s, t.tableoid FROM ONLY %s t "
					 "WHERE ROW(%s) IS NOT NULL AND NOT EXISTS (SELECT FROM ONLY %s k "
					 "WHERE k.holder OPERATOR(pg_catalog.=) %s::pg_catalog.regclass AND %s)",
					 regname, cols.data, tcols.data, tblname, tcols.data, regname, tbllit, match);

	/*
	 * A key the table holds twice is not seen by the above where the
	 * registry already has it: then the table holds more keys than the
	 * registry records for it.
	 */
	initStringInfo(&cmp);
	appendStringInfo(&cmp,
					 "SELECT (SELECT pg_catalog.count(*) FROM ONLY %s k "
					 "        WHERE k.holder OPERATOR(pg_catalog.=) %s::pg_catalog.regclass) "
					 "OPERATOR(pg_catalog.=) "
					 "(SELECT pg_catalog.count(*) FROM ONLY %s t WHERE ROW(%s) IS NOT NULL)",
					 regname, tbllit, tblname, tcols.data);
	/* the locks stay until the transaction ends */
	table_close(regrel, NoLock);
	table_close(rel, NoLock);

	SPI_connect();
	GetUserIdAndSecContext(&save_userid, &save_sec_context);
	SetUserIdAndSecContext(owner,
						   save_sec_context | SECURITY_RESTRICTED_OPERATION |
						   SECURITY_NOFORCE_RLS);
	nestlevel = NewGUCNestLevel();
	errcallback.callback = registry_write_error_callback;
	errcallback.arg = barename;
	errcallback.previous = error_context_stack;
	error_context_stack = &errcallback;
	if (SPI_execute(del.data, false, 0) != SPI_OK_DELETE ||
		SPI_execute(dead.data, false, 0) != SPI_OK_DELETE)
		elog(ERROR, "could not purge keys from registry %u", reg);
	if (SPI_execute(ins.data, false, 0) != SPI_OK_INSERT)
		elog(ERROR, "could not enter keys into registry %u", reg);
	if (SPI_execute(cmp.data, false, 1) != SPI_OK_SELECT || SPI_processed != 1)
		elog(ERROR, "could not compare registry %u with table %u", reg, relid);
	error_context_stack = errcallback.previous;
	if (!DatumGetBool(SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull)) ||
		isnull)
		ereport(ERROR,
				(errcode(ERRCODE_UNIQUE_VIOLATION),
				 errmsg("table %s holds a key of hierarchy key \"%s\" more than once",
						tblname, barename)));
	AtEOXact_GUC(false, nestlevel);
	SetUserIdAndSecContext(save_userid, save_sec_context);
	if (SPI_finish() != SPI_OK_FINISH)
		elog(ERROR, "SPI_finish failed");
	PG_RETURN_VOID();
}

/*
 * install_guard(tbl regclass): the triggers that watch a class table for the
 * disappearance of referenced objects.  Three of them: DELETE and UPDATE OF
 * the identity; UPDATE that changes the identity without naming it (a BEFORE
 * trigger assigning to NEW), which a column-specific trigger never sees; and
 * TRUNCATE.
 *
 * As with foreign keys, a role that may reference a class need not be
 * allowed to create triggers on it.  So the caller must own the table or
 * hold REFERENCES on it or on a class above it (the privilege on a class
 * covers its subclasses, as it does in reference()), and the triggers are
 * then created as the table's owner.
 */
/* the tables a table inherits from directly, read with a current catalog snapshot */
static List *
direct_parents(Oid relid)
{
	Relation	inh;
	SysScanDesc scan;
	ScanKeyData key;
	HeapTuple	tup;
	List	   *parents = NIL;

	inh = table_open(InheritsRelationId, AccessShareLock);
	ScanKeyInit(&key, Anum_pg_inherits_inhrelid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(relid));
	scan = systable_beginscan(inh, InheritsRelidSeqnoIndexId, true, NULL, 1, &key);
	while (HeapTupleIsValid(tup = systable_getnext(scan)))
		parents = lappend_oid(parents, ((Form_pg_inherits) GETSTRUCT(tup))->inhparent);
	systable_endscan(scan);
	table_close(inh, AccessShareLock);
	return parents;
}

static bool
may_guard(Oid relid, Oid user, int depth)
{
	ListCell   *lc;

	bool		missing = false;

	/* a parent is read from pg_inherits unlocked and may be gone by now */
	if (!SearchSysCacheExists1(RELOID, ObjectIdGetDatum(relid)))
		return false;
	if (object_ownercheck(RelationRelationId, relid, user) ||
		(pg_class_aclcheck_ext(relid, user, ACL_REFERENCES, &missing) == ACLCHECK_OK && !missing))
		return true;
	if (depth > MAX_HIERARCHY_DEPTH)
		return false;

	foreach(lc, direct_parents(relid))
	{
		if (may_guard(lfirst_oid(lc), user, depth + 1))
			return true;
	}
	return false;
}

/*
 * involved(tbl regclass): does pg_objects have a stake in this table?  True
 * if the table, or a table it inherits from, is a class or carries one of
 * the extension's triggers (reference checks, guards, hierarchy keys).
 *
 * Unlike a query on the catalogs, this answer does not depend on the
 * transaction's snapshot: the relation cache and catalog scans always show
 * the latest committed state.  The event triggers use it to decide, under
 * REPEATABLE READ and SERIALIZABLE, whether they must refuse to work.
 */
static bool
table_involved(Oid relid, int depth)
{
	Relation	rel = try_relation_open(relid, AccessShareLock);
	bool		found = false;
	ListCell   *lc;

	if (rel == NULL)
		return false;
	if (objects_class_info(rel)->self_attno != 0)
		found = true;
	else if (rel->trigdesc != NULL)
	{
		for (int i = 0; i < rel->trigdesc->numtriggers; i++)
		{
			if (strncmp(rel->trigdesc->triggers[i].tgname, "objects_", 8) == 0)
			{
				found = true;
				break;
			}
		}
	}
	relation_close(rel, AccessShareLock);
	if (found || depth > MAX_HIERARCHY_DEPTH)
		return found;

	foreach(lc, direct_parents(relid))
	{
		if (table_involved(lfirst_oid(lc), depth + 1))
			return true;
	}
	return false;
}

PG_FUNCTION_INFO_V1(objects_involved);
Datum
objects_involved(PG_FUNCTION_ARGS)
{
	PG_RETURN_BOOL(table_involved(PG_GETARG_OID(0), 0));
}

PG_FUNCTION_INFO_V1(objects_install_guard);
Datum
objects_install_guard(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OID(0);
	Relation	rel = objects_table_open(relid, AccessShareLock);
	ClassInfo  *info = objects_class_info(rel);
	Oid			owner = rel->rd_rel->relowner;
	const char *tbl;
	const char *col;
	StringInfoData sql[N_GUARD_TRIGGERS];
	const char *names[N_GUARD_TRIGGERS] = {"objects_ref_guard", "objects_ref_guard_recheck",
	"objects_ref_guard_truncate", "objects_ref_guard_act"};
	bool		present[N_GUARD_TRIGGERS] = {false};
	bool		complete = true;
	Oid			guardfn;
	Oid			save_userid;
	int			save_sec_context;
	bool		connected = false;

	if (info->self_attno == 0)
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("\"%s\" is not a class", RelationGetRelationName(rel))));
	/* nothing to do, nothing to be allowed: e.g. after ALTER TABLE ... OWNER TO */
	guardfn = LookupFuncName(list_make2(makeString(OBJECTS_SCHEMA), makeString("ri_guard")),
							 0, NULL, false);
	if (rel->trigdesc != NULL)
	{
		for (int t = 0; t < rel->trigdesc->numtriggers; t++)
		{
			Trigger    *trigger = &rel->trigdesc->triggers[t];

			for (int i = 0; i < N_GUARD_TRIGGERS; i++)
			{
				if (strcmp(trigger->tgname, names[i]) != 0)
					continue;

				/*
				 * A trigger that merely has the name (anyone with the TRIGGER
				 * privilege can make one) must not pass for the guard.
				 */
				if (trigger->tgfoid != guardfn)
					ereport(ERROR,
							(errcode(ERRCODE_DUPLICATE_OBJECT),
							 errmsg("trigger \"%s\" on \"%s\" is in the way of the guard for checked references",
									names[i], RelationGetRelationName(rel)),
							 errhint("Rename or drop it.")));
				present[i] = true;
			}
		}
	}
	for (int i = 0; i < N_GUARD_TRIGGERS; i++)
	{
		if (!present[i])
			complete = false;
	}
	if (complete)
	{
		table_close(rel, NoLock);
		PG_RETURN_VOID();
	}
	if (!may_guard(relid, GetUserId(), 0))
		aclcheck_error(ACLCHECK_NO_PRIV, OBJECT_TABLE, RelationGetRelationName(rel));

	tbl = quote_qualified_identifier(get_namespace_name(RelationGetNamespace(rel)),
									 RelationGetRelationName(rel));
	/* a copy: quote_identifier() returns its argument where it needs no quotes */
	col = pstrdup(quote_identifier(NameStr(TupleDescAttr(RelationGetDescr(rel),
														 info->self_attno - 1)->attname)));
	table_close(rel, NoLock);

	for (int i = 0; i < N_GUARD_TRIGGERS; i++)
		initStringInfo(&sql[i]);
	appendStringInfo(&sql[0],
					 "CREATE CONSTRAINT TRIGGER objects_ref_guard AFTER DELETE OR UPDATE OF %s ON %s "
					 "DEFERRABLE INITIALLY IMMEDIATE FOR EACH ROW "
					 "EXECUTE FUNCTION " OBJECTS_SCHEMA ".ri_guard()", col, tbl);
	appendStringInfo(&sql[1],
					 "CREATE CONSTRAINT TRIGGER objects_ref_guard_recheck AFTER UPDATE ON %s "
					 "DEFERRABLE INITIALLY IMMEDIATE FOR EACH ROW "
					 "WHEN (" OBJECTS_SCHEMA ".ref_distinct(OLD.%s, NEW.%s)) "
					 "EXECUTE FUNCTION " OBJECTS_SCHEMA ".ri_guard()", tbl, col, col);
	appendStringInfo(&sql[2],
					 "CREATE TRIGGER objects_ref_guard_truncate AFTER TRUNCATE ON %s "
					 "FOR EACH STATEMENT EXECUTE FUNCTION " OBJECTS_SCHEMA ".ri_guard()", tbl);
	/* not a constraint trigger: ON DELETE actions are never deferred */
	appendStringInfo(&sql[3],
					 "CREATE TRIGGER objects_ref_guard_act AFTER DELETE ON %s "
					 "FOR EACH ROW EXECUTE FUNCTION " OBJECTS_SCHEMA ".ri_guard('act')", tbl);

	GetUserIdAndSecContext(&save_userid, &save_sec_context);
	for (int i = 0; i < N_GUARD_TRIGGERS; i++)
	{
		if (present[i])
			continue;
		if (!connected)
		{
			SPI_connect();
			SetUserIdAndSecContext(owner, save_sec_context | SECURITY_LOCAL_USERID_CHANGE);
			connected = true;
		}
		if (SPI_execute(sql[i].data, false, 0) != SPI_OK_UTILITY)
			elog(ERROR, "could not create trigger \"%s\"", names[i]);
	}
	if (connected)
	{
		SetUserIdAndSecContext(save_userid, save_sec_context);
		if (SPI_finish() != SPI_OK_FINISH)
			elog(ERROR, "SPI_finish failed");
	}
	PG_RETURN_VOID();
}
