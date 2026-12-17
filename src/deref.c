/*
 * deref.c
 *
 * Following references.
 *
 * A reference names the table that holds the object, so dereferencing is a
 * single probe of that table's identity index no matter how many tables the
 * hierarchy has.  (A join against the hierarchy root, by contrast, probes
 * the index of every table in the hierarchy.)
 *
 * Scan caching
 * ------------
 * Opening the table and its index and setting up an index scan costs about
 * twice as much as the probe itself, so each call site keeps a few scans
 * open between calls.  What makes that delicate is lifetime: the call site's
 * state lives in fn_mcxt, which may be destroyed at the end of the query, at
 * the end of the transaction (PL/pgSQL simple expressions), or not before an
 * error has unwound everything.  The rules that keep it safe:
 *
 *   - Between calls a cached scan holds no buffer pins, only relcache
 *     references and a tuple descriptor pin.  These belong to a private,
 *     parentless ResourceOwner, so no query- or transaction-level owner
 *     releases them behind our back or complains that they leaked.
 *   - We release them ourselves: when fn_mcxt goes away, before commit, on
 *     abort, on abort of the subtransaction that created them, and before
 *     utility commands (so that DDL never sees a table as "in use" merely
 *     because of our cache).
 *   - Heavyweight locks are taken under the caller's owner and so are held
 *     to the end of the transaction as usual.
 *   - A scan is revalidated on every call against the class cache, which
 *     follows relcache invalidation.
 */
#include "pg_objects.h"

#include "access/genam.h"
#include "access/htup_details.h"
#include "access/relation.h"
#include "access/table.h"
#include "access/tableam.h"
#include "access/tupconvert.h"
#include "access/xact.h"
#include "catalog/pg_class.h"
#include "executor/tuptable.h"
#include "funcapi.h"
#include "lib/ilist.h"
#include "miscadmin.h"
#include "storage/lmgr.h"
#include "catalog/namespace.h"
#include "executor/executor.h"
#include "nodes/parsenodes.h"
#include "tcop/pquery.h"
#include "tcop/utility.h"
#include "utils/portal.h"
#include "executor/execdesc.h"
#include "nodes/execnodes.h"
#include "utils/acl.h"
#include "utils/builtins.h"
#include "utils/datum.h"
#include "utils/fmgrprotos.h"
#include "utils/inval.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/resowner.h"
#include "utils/rls.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"
#include "utils/typcache.h"

PG_FUNCTION_INFO_V1(objref_deref);
PG_FUNCTION_INFO_V1(objref_exists);
PG_FUNCTION_INFO_V1(objref_follow);
PG_FUNCTION_INFO_V1(objref_get_text);
PG_FUNCTION_INFO_V1(objref_to_json);
PG_FUNCTION_INFO_V1(objects_self_column);
PG_FUNCTION_INFO_V1(objects_self_index);

/* ---- cached scans ---- */

typedef struct ScanCache
{
	dlist_node	node;			/* in live_scans while open */
	bool		open;
	bool		busy;			/* a probe is in progress (or was interrupted) */
	bool		portal_query;	/* belongs to a query that is still running */
	Oid			relid;
	uint64		generation;		/* of the ClassInfo the scan was built from */
	Oid			userid;			/* whose privileges were checked */
	Oid			eq_proc;
	SubTransactionId subid;
	ResourceOwner owner;
	Relation	rel;
	Relation	idx;
	IndexScanDesc scan;
	TupleTableSlot *slot;
} ScanCache;

#define FETCH_SCAN_SLOTS 4

typedef struct FetchState
{
	MemoryContext mcxt;
	MemoryContextCallback callback;
	Oid			declared;		/* class named by a cast, if any */
	int			next_victim;
	ScanCache	scans[FETCH_SCAN_SLOTS];
} FetchState;

static dlist_head live_scans = DLIST_STATIC_INIT(live_scans);
static ProcessUtility_hook_type prev_ProcessUtility = NULL;
static ExecutorStart_hook_type prev_ExecutorStart = NULL;
static ExecutorEnd_hook_type prev_ExecutorEnd = NULL;

/*
 * The executor memory contexts of the queries that are running right now,
 * innermost last.  A call site that lives in one of them belongs to a query
 * in progress; anything else (a PL/pgSQL expression, say) is merely cached.
 */
typedef struct LiveQuery
{
	MemoryContext cxt;
	SubTransactionId subid;
} LiveQuery;

static LiveQuery *live_queries = NULL;
static int	n_live_queries = 0;
static int	max_live_queries = 0;

static bool
query_is_live(MemoryContext cxt)
{
	for (int i = n_live_queries - 1; i >= 0; i--)
		if (live_queries[i].cxt == cxt)
			return true;
	return false;
}

static void
objects_ExecutorStart(QueryDesc *queryDesc, int eflags)
{
	if (prev_ExecutorStart)
		prev_ExecutorStart(queryDesc, eflags);
	else
		standard_ExecutorStart(queryDesc, eflags);

	if (queryDesc->estate == NULL)
		return;
	if (n_live_queries >= max_live_queries)
	{
		/* the new size counts only once the memory is there */
		int			newmax = (max_live_queries == 0) ? 16 : max_live_queries * 2;

		live_queries = (live_queries == NULL) ?
			MemoryContextAlloc(TopMemoryContext, sizeof(LiveQuery) * newmax) :
			repalloc(live_queries, sizeof(LiveQuery) * newmax);
		max_live_queries = newmax;
	}
	live_queries[n_live_queries].cxt = queryDesc->estate->es_query_cxt;
	live_queries[n_live_queries].subid = GetCurrentSubTransactionId();
	n_live_queries++;
}

static void
objects_ExecutorEnd(QueryDesc *queryDesc)
{
	if (queryDesc->estate != NULL)
	{
		MemoryContext cxt = queryDesc->estate->es_query_cxt;

		for (int i = n_live_queries - 1; i >= 0; i--)
		{
			if (live_queries[i].cxt == cxt)
			{
				memmove(&live_queries[i], &live_queries[i + 1],
						sizeof(LiveQuery) * (n_live_queries - i - 1));
				n_live_queries--;
				break;
			}
		}
	}
	if (prev_ExecutorEnd)
		prev_ExecutorEnd(queryDesc);
	else
		standard_ExecutorEnd(queryDesc);
}

/*
 * Release everything a private owner holds, quietly, and delete it.  The
 * owner never holds locks; "top level" merely tells the lock phase that
 * there is no parent to hand any to.
 */
static void
owner_destroy(ResourceOwner owner)
{
	ResourceOwnerRelease(owner, RESOURCE_RELEASE_BEFORE_LOCKS, false, true);
	ResourceOwnerRelease(owner, RESOURCE_RELEASE_LOCKS, false, true);
	ResourceOwnerRelease(owner, RESOURCE_RELEASE_AFTER_LOCKS, false, true);
	ResourceOwnerDelete(owner);
}

/*
 * Give up a cached scan's resources.  With "graceful", also end the scan
 * properly and free its memory; without, just drop the references (the only
 * thing that is safe once an error has interrupted a probe, and all that is
 * needed when the memory is about to disappear anyway).
 */
static void
scan_release(ScanCache *sc, bool graceful)
{
	ResourceOwner owner = sc->owner;

	if (!sc->open)
		return;
	sc->open = false;
	dlist_delete(&sc->node);

	if (graceful && !sc->busy)
	{
		ResourceOwner save = CurrentResourceOwner;

		CurrentResourceOwner = owner;
		PG_TRY();
		{
			index_endscan(sc->scan);
			ExecDropSingleTupleTableSlot(sc->slot);
			index_close(sc->idx, NoLock);
			table_close(sc->rel, NoLock);
		}
		PG_CATCH();
		{
			/* the owner must not outlive the scan, with its pins, either way */
			CurrentResourceOwner = save;
			sc->owner = NULL;
			owner_destroy(owner);
			PG_RE_THROW();
		}
		PG_END_TRY();
		CurrentResourceOwner = save;
	}

	sc->owner = NULL;
	owner_destroy(owner);
}

static void
release_all_scans(bool graceful)
{
	while (!dlist_is_empty(&live_scans))
		scan_release(dlist_container(ScanCache, node, dlist_head_node(&live_scans)),
					 graceful);
}

/*
 * Before a utility command: let go of the scans that are merely cached, so
 * that DDL does not find a table "in use" because of, say, an assignment
 * PL/pgSQL evaluated earlier in the transaction.  Scans of a query that is
 * still running - an open cursor, or the query the command was called from -
 * are kept: such a table really is in use, and PostgreSQL must be allowed to
 * say so, as it would for a join.  Otherwise the query would go on reading a
 * table that was rewritten under it.
 */
static void
release_idle_scans(void)
{
	dlist_mutable_iter iter;

	dlist_foreach_modify(iter, &live_scans)
	{
		ScanCache  *sc = dlist_container(ScanCache, node, iter.cur);

		if (!sc->portal_query)
			scan_release(sc, true);
	}
}

static void
fetch_state_reset_callback(void *arg)
{
	FetchState *fs = (FetchState *) arg;

	for (int i = 0; i < FETCH_SCAN_SLOTS; i++)
		scan_release(&fs->scans[i], false);
}

static void
objects_xact_callback(XactEvent event, void *arg)
{
	switch (event)
	{
		case XACT_EVENT_PRE_COMMIT:
		case XACT_EVENT_PARALLEL_PRE_COMMIT:
		case XACT_EVENT_PRE_PREPARE:
		case XACT_EVENT_ABORT:
		case XACT_EVENT_PARALLEL_ABORT:
			/* the memory of these scans is about to go away with its context */
			release_all_scans(false);
			n_live_queries = 0;
			break;
		default:
			break;
	}
}

static void
objects_subxact_callback(SubXactEvent event, SubTransactionId mySubid,
						 SubTransactionId parentSubid, void *arg)
{
	dlist_mutable_iter iter;

	if (event != SUBXACT_EVENT_ABORT_SUB && event != SUBXACT_EVENT_COMMIT_SUB)
		return;
	if (event == SUBXACT_EVENT_ABORT_SUB)
	{
		/* queries the subtransaction started never reached ExecutorEnd */
		while (n_live_queries > 0 &&
			   live_queries[n_live_queries - 1].subid == mySubid)
			n_live_queries--;
	}
	else
	{
		/* they now stand or fall with the parent */
		for (int i = 0; i < n_live_queries; i++)
			if (live_queries[i].subid == mySubid)
				live_queries[i].subid = parentSubid;
	}
	dlist_foreach_modify(iter, &live_scans)
	{
		ScanCache  *sc = dlist_container(ScanCache, node, iter.cur);

		if (sc->subid != mySubid)
			continue;
		if (event == SUBXACT_EVENT_ABORT_SUB)
		{
			/*
			 * The call site's memory may live on (a PL/pgSQL loop with an
			 * exception block), so end the scan properly rather than leak
			 * it - unless the error struck in the middle of a probe.
			 */
			scan_release(sc, true);
		}
		else
			sc->subid = parentSubid;
	}
}

/*
 * ALTER TABLE cls NO INHERIT parent: the table would keep its objects, but
 * references scoped to the class it leaves would no longer cover them, and
 * the class's keys would no longer bind it.  (The objects_adopt event
 * trigger catches the plain case in sessions that have not loaded this
 * library; only here can NO INHERIT a, INHERIT b be told apart.)
 */
static void
refuse_leaving_hierarchy(AlterTableStmt *stmt)
{
	ListCell   *lc;
	bool		found = false;
	Oid			relid;
	Relation	rel;

	foreach(lc, stmt->cmds)
	{
		if (lfirst_node(AlterTableCmd, lc)->subtype == AT_DropInherit)
			found = true;
	}
	if (!found || stmt->relation == NULL)
		return;
	relid = RangeVarGetRelid(stmt->relation, NoLock, true);
	if (!OidIsValid(relid) || get_rel_relkind(relid) != RELKIND_RELATION)
		return;
	rel = try_table_open(relid, AccessShareLock);
	if (rel == NULL)
		return;
	if (objects_class_info(rel)->self_attno != 0)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("class \"%s\" cannot be removed from its hierarchy",
						RelationGetRelationName(rel)),
				 errhint("Create a new table and move the rows instead.")));

	/*
	 * Sessions cache inheritance trees until a relcache invalidation, and
	 * leaving a parent that has no columns and no constraints sends none.
	 */
	CacheInvalidateRelcache(rel);
	table_close(rel, AccessShareLock);
}

static void
objects_ProcessUtility(PlannedStmt *pstmt, const char *queryString,
					   bool readOnlyTree, ProcessUtilityContext context,
					   ParamListInfo params, QueryEnvironment *queryEnv,
					   DestReceiver *dest, QueryCompletion *qc)
{
	/*
	 * DDL must not find a table "in use" because of our cache.  Commands
	 * that cannot care, and that a session may issue once per row, leave
	 * the cache alone.
	 */
	if (IsA(pstmt->utilityStmt, AlterTableStmt))
		refuse_leaving_hierarchy((AlterTableStmt *) pstmt->utilityStmt);

	switch (nodeTag(pstmt->utilityStmt))
	{
		case T_FetchStmt:
		case T_ExecuteStmt:
		case T_PrepareStmt:
		case T_DeallocateStmt:
		case T_DeclareCursorStmt:
		case T_ClosePortalStmt:
		case T_TransactionStmt:
		case T_VariableSetStmt:
		case T_VariableShowStmt:
		case T_ExplainStmt:
		case T_DoStmt:
		case T_CallStmt:
		case T_NotifyStmt:
		case T_ListenStmt:
		case T_UnlistenStmt:
			break;
		default:
			release_idle_scans();
			break;
	}
	if (prev_ProcessUtility)
		prev_ProcessUtility(pstmt, queryString, readOnlyTree, context,
							params, queryEnv, dest, qc);
	else
		standard_ProcessUtility(pstmt, queryString, readOnlyTree, context,
								params, queryEnv, dest, qc);
}

void
objects_deref_init(void)
{
	RegisterXactCallback(objects_xact_callback, NULL);
	RegisterSubXactCallback(objects_subxact_callback, NULL);
	prev_ProcessUtility = ProcessUtility_hook;
	ProcessUtility_hook = objects_ProcessUtility;
	prev_ExecutorStart = ExecutorStart_hook;
	ExecutorStart_hook = objects_ExecutorStart;
	prev_ExecutorEnd = ExecutorEnd_hook;
	ExecutorEnd_hook = objects_ExecutorEnd;
}

/* The per-call-site state lives at the start of whatever fn_extra holds. */
static FetchState *
fetch_state_init(FetchState *fs, MemoryContext mcxt)
{
	memset(fs, 0, sizeof(FetchState));
	fs->mcxt = mcxt;
	fs->callback.func = fetch_state_reset_callback;
	fs->callback.arg = fs;
	MemoryContextRegisterResetCallback(mcxt, &fs->callback);
	return fs;
}

/*
 * May the current user read objects stored in rel?  As for a query through
 * an inheritance parent, the right to read the class named by the cast
 * (declared) covers its subclasses; without a cast, the table itself must be
 * readable.  It is the whole row that is returned, so column privileges do
 * not count.  Row-level security on either table is something a probe would
 * bypass, so it is refused.
 */
static void
check_read_permission(Relation rel, Oid declared)
{
	Oid			relid = RelationGetRelid(rel);
	AclResult	aclresult = pg_class_aclcheck(relid, GetUserId(), ACL_SELECT);

	if (aclresult != ACLCHECK_OK && OidIsValid(declared) && declared != relid &&
		pg_class_aclcheck(declared, GetUserId(), ACL_SELECT) == ACLCHECK_OK)
		aclresult = ACLCHECK_OK;
	if (aclresult != ACLCHECK_OK)
		aclcheck_error(aclresult, OBJECT_TABLE, RelationGetRelationName(rel));
	if (check_enable_rls(relid, InvalidOid, true) == RLS_ENABLED ||
		(OidIsValid(declared) && declared != relid &&
		 check_enable_rls(declared, InvalidOid, true) == RLS_ENABLED))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("cannot dereference into \"%s\" because row-level security applies to it",
						RelationGetRelationName(rel)),
				 errhint("Join against the table instead.")));
}

/*
 * Open a scan on the class table relid.  Returns false if the table does
 * not exist or is not a class.
 */
static bool
scan_open(FetchState *fs, ScanCache *sc, Oid relid)
{
	ResourceOwner owner;
	ResourceOwner save = CurrentResourceOwner;
	MemoryContext oldcxt;
	ClassInfo  *info;
	volatile bool ok = false;

	Assert(!sc->open);

	if (!OidIsValid(relid) || get_rel_relkind(relid) != RELKIND_RELATION)
		return false;

	/* no lock on a table the user has no business with */
	{
		bool		missing = false;

		if (pg_class_aclcheck_ext(relid, GetUserId(), ACL_SELECT, &missing) != ACLCHECK_OK &&
			!missing &&
			!(OidIsValid(fs->declared) &&
			  pg_class_aclcheck(fs->declared, GetUserId(), ACL_SELECT) == ACLCHECK_OK))
		{
			char	   *name = get_rel_name(relid);

			if (name != NULL)
				aclcheck_error(ACLCHECK_NO_PRIV, OBJECT_TABLE, name);
		}
		if (missing)
			return false;
	}

	/* lock under the caller's owner: held until end of transaction */
	LockRelationOid(relid, AccessShareLock);
	if (!SearchSysCacheExists1(RELOID, ObjectIdGetDatum(relid)))
	{
		UnlockRelationOid(relid, AccessShareLock);
		return false;
	}

	owner = ResourceOwnerCreate(NULL, "pg_objects cached scan");
	oldcxt = MemoryContextSwitchTo(fs->mcxt);
	PG_TRY();
	{
		CurrentResourceOwner = owner;
		sc->rel = table_open(relid, NoLock);
		info = objects_class_info(sc->rel);
		if (info->self_attno != 0)
		{
			if (!OidIsValid(info->self_index))
				ereport(ERROR,
						(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
						 errmsg("class \"%s\" has no unique index on its identity column",
								RelationGetRelationName(sc->rel)),
						 errhint("Run objects.adopt('%s') to repair it.",
								 RelationGetRelationName(sc->rel))));
			check_read_permission(sc->rel, fs->declared);

			CurrentResourceOwner = save;
			LockRelationOid(info->self_index, AccessShareLock);
			CurrentResourceOwner = owner;

			sc->idx = index_open(info->self_index, NoLock);
			sc->slot = table_slot_create(sc->rel, NULL);
#if PG_VERSION_NUM >= 180000
			sc->scan = index_beginscan(sc->rel, sc->idx, GetActiveSnapshot(),
									   NULL, 1, 0);
#else
			sc->scan = index_beginscan(sc->rel, sc->idx, GetActiveSnapshot(),
									   1, 0);
#endif
			sc->relid = relid;
			sc->generation = info->generation;
			sc->eq_proc = info->eq_proc;
			sc->userid = GetUserId();
			ok = true;
		}
		/* we are in the query's context, and may be back for every row */
		pfree(info);
	}
	PG_CATCH();
	{
		CurrentResourceOwner = save;
		MemoryContextSwitchTo(oldcxt);
		owner_destroy(owner);
		PG_RE_THROW();
	}
	PG_END_TRY();
	CurrentResourceOwner = save;
	MemoryContextSwitchTo(oldcxt);

	if (!ok)
	{
		/* a well-formed reference to a table that is not a class */
		owner_destroy(owner);
		return false;
	}

	sc->owner = owner;
	sc->subid = GetCurrentSubTransactionId();
	sc->busy = false;
	sc->open = true;
	sc->portal_query = query_is_live(fs->mcxt) ||
		(ActivePortal != NULL && ActivePortal->queryDesc != NULL &&
		 ActivePortal->queryDesc->estate != NULL &&
		 ActivePortal->queryDesc->estate->es_query_cxt == fs->mcxt);
	dlist_push_tail(&live_scans, &sc->node);
	return true;
}

/*
 * Fetch the object a reference points to, as a palloc'd copy of its row.
 * *rel_out is the table holding it; it stays open (and locked) at least
 * until the next fetch through the same state.  Returns NULL if the
 * reference dangles.
 */
static HeapTuple
fetch_object(FetchState *fs, const ObjRef *ref, Relation *rel_out)
{
	ScanCache  *sc = NULL;
	ScanKeyData key;
	HeapTuple	tuple = NULL;
	MemoryContext callercxt;
	bool		found;

	for (int i = 0; i < FETCH_SCAN_SLOTS; i++)
	{
		if (fs->scans[i].open && fs->scans[i].relid == ref->relid)
		{
			sc = &fs->scans[i];
			break;
		}
	}

	if (sc != NULL)
	{
		if (sc->busy)
		{
			/* an earlier probe was interrupted by an error */
			scan_release(sc, false);
			sc = NULL;
		}
		else if (objects_class_generation(sc->rel) != sc->generation)
		{
			scan_release(sc, true);
			sc = NULL;
		}
		else if (sc->userid != GetUserId())
		{
			check_read_permission(sc->rel, fs->declared);
			sc->userid = GetUserId();
		}
	}

	if (sc == NULL)
	{
		for (int i = 0; i < FETCH_SCAN_SLOTS; i++)
		{
			if (!fs->scans[i].open)
			{
				sc = &fs->scans[i];
				break;
			}
		}
		if (sc == NULL)
		{
			sc = &fs->scans[fs->next_victim];
			fs->next_victim = (fs->next_victim + 1) % FETCH_SCAN_SLOTS;
			scan_release(sc, true);
		}
		if (!scan_open(fs, sc, ref->relid))
			return NULL;
	}

	ScanKeyInit(&key, 1, BTEqualStrategyNumber, sc->eq_proc, PointerGetDatum(ref));
	sc->busy = true;
	sc->scan->xs_snapshot = GetActiveSnapshot();

	/*
	 * Every call into the scan runs in the memory context the scan lives in.
	 * An index access method may allocate scan-lifetime memory lazily during
	 * any call - btree does so for its list of killed items the first time
	 * it meets a dead index entry - and our caller's context is typically
	 * reset after each row, which would leave the scan pointing into freed
	 * memory.  Only the copy of the row we return belongs to the caller.
	 */
	callercxt = MemoryContextSwitchTo(fs->mcxt);
	index_rescan(sc->scan, &key, 1, NULL, 0);
	found = index_getnext_slot(sc->scan, ForwardScanDirection, sc->slot);
	(void) MemoryContextSwitchTo(callercxt);
	if (found)
		tuple = ExecCopySlotHeapTuple(sc->slot);
	(void) MemoryContextSwitchTo(fs->mcxt);
	/* leave no buffer pins behind */
	ExecClearTuple(sc->slot);
	index_rescan(sc->scan, &key, 1, NULL, 0);
	(void) MemoryContextSwitchTo(callercxt);
	sc->busy = false;

	*rel_out = sc->rel;
	return tuple;
}

static FetchState *
get_fetch_state(FunctionCallInfo fcinfo)
{
	FetchState *fs = (FetchState *) fcinfo->flinfo->fn_extra;

	if (fs == NULL)
	{
		fs = (FetchState *) MemoryContextAlloc(fcinfo->flinfo->fn_mcxt,
											   sizeof(FetchState));
		fetch_state_init(fs, fcinfo->flinfo->fn_mcxt);
		fcinfo->flinfo->fn_extra = fs;
	}
	return fs;
}

/* ---- deref(ref, anyelement) ---- */

#define DEREF_CLASS_SLOTS 8

typedef struct DerefClassState
{
	Oid			relid;
	uint64		generation;
	TupleDesc	indesc;			/* our own copy of the class's descriptor */
	TupleDesc	outdesc;		/* our own copy of the target descriptor */
	TupleConversionMap *map;	/* NULL if rows are physically compatible */
} DerefClassState;

typedef struct DerefState
{
	FetchState	fetch;			/* must be first */
	Oid			target_typid;
	Oid			target_relid;
	int			next_slot;
	DerefClassState cls[DEREF_CLASS_SLOTS];
} DerefState;

static DerefClassState *
deref_class_state(DerefState *state, Relation rel, uint64 generation)
{
	Oid			relid = RelationGetRelid(rel);
	DerefClassState *cs = NULL;
	MemoryContext oldcxt;

	for (int i = 0; i < DEREF_CLASS_SLOTS; i++)
	{
		if (state->cls[i].relid == relid)
		{
			cs = &state->cls[i];
			if (cs->generation == generation)
				return cs;
			break;
		}
	}
	if (cs == NULL)
	{
		cs = &state->cls[state->next_slot];
		state->next_slot = (state->next_slot + 1) % DEREF_CLASS_SLOTS;
	}

	/*
	 * (Re)build.  What the slot held goes first: a query whose rows are
	 * spread over more classes than there are slots, or that runs while
	 * other sessions change the schema, gets here over and over.
	 */
	cs->relid = InvalidOid;
	if (cs->map != NULL)
		free_conversion_map(cs->map);
	cs->map = NULL;
	if (cs->indesc != NULL)
		FreeTupleDesc(cs->indesc);
	cs->indesc = NULL;
	if (cs->outdesc != NULL)
		FreeTupleDesc(cs->outdesc);
	cs->outdesc = NULL;
	oldcxt = MemoryContextSwitchTo(state->fetch.mcxt);
	/* with constraints: the "missing" values of fast-default columns live there */
	cs->indesc = CreateTupleDescCopyConstr(RelationGetDescr(rel));
	cs->outdesc = lookup_rowtype_tupdesc_copy(state->target_typid, -1);
	cs->map = convert_tuples_by_name(cs->indesc, cs->outdesc);
	MemoryContextSwitchTo(oldcxt);
	cs->generation = generation;
	cs->relid = relid;
	return cs;
}

/*
 * deref(ref, anyelement) returns anyelement
 *
 * The second argument only carries the static type: the row type of a class
 * table.  Returns the object as that type, or NULL if the reference dangles
 * or the object is not an instance of the class (as SQL's TREAT would).
 */
Datum
objref_deref(PG_FUNCTION_ARGS)
{
	DerefState *state = (DerefState *) fcinfo->flinfo->fn_extra;
	ObjRef	   *ref;
	Relation	rel;
	HeapTuple	tuple;
	Datum		result;

	if (state == NULL)
	{
		Oid			typid = get_fn_expr_rettype(fcinfo->flinfo);
		Oid			typrelid = OidIsValid(typid) ? get_typ_typrelid(typid) : InvalidOid;

		if (!OidIsValid(typrelid) || get_rel_relkind(typrelid) != RELKIND_RELATION)
			ereport(ERROR,
					(errcode(ERRCODE_DATATYPE_MISMATCH),
					 errmsg("the second argument of deref() must have the row type of a table"),
					 errhint("For example: objects.deref(r, NULL::person)")));
		state = (DerefState *) MemoryContextAllocZero(fcinfo->flinfo->fn_mcxt,
													  sizeof(DerefState));
		fetch_state_init(&state->fetch, fcinfo->flinfo->fn_mcxt);
		state->fetch.declared = typrelid;
		state->target_typid = typid;
		state->target_relid = typrelid;
		fcinfo->flinfo->fn_extra = state;
	}

	if (PG_ARGISNULL(0))
		PG_RETURN_NULL();
	ref = PG_GETARG_OBJREF_P(0);

	if (!objects_is_subclass(ref->relid, state->target_relid))
		PG_RETURN_NULL();
	tuple = fetch_object(&state->fetch, ref, &rel);
	if (tuple == NULL)
		PG_RETURN_NULL();

	if (ref->relid == state->target_relid)
		result = heap_copy_tuple_as_datum(tuple, RelationGetDescr(rel));
	else
	{
		DerefClassState *cs = deref_class_state(state, rel,
												objects_class_generation(rel));

		if (cs->map != NULL)
		{
			HeapTuple	converted = execute_attr_map_tuple(tuple, cs->map);

			result = heap_copy_tuple_as_datum(converted, cs->outdesc);
			heap_freetuple(converted);
		}
		else if (HeapTupleHeaderGetNatts(tuple->t_data) < RelationGetDescr(rel)->natts)
		{
			/*
			 * Same layout, but the stored tuple is short of columns the
			 * subclass added later with a default.  Only the subclass's
			 * descriptor knows those defaults; the class's may not have any.
			 */
			TupleDesc	indesc = RelationGetDescr(rel);
			Datum	   *values = (Datum *) palloc(sizeof(Datum) * indesc->natts);
			bool	   *nulls = (bool *) palloc(sizeof(bool) * indesc->natts);
			HeapTuple	full;

			heap_deform_tuple(tuple, indesc, values, nulls);
			full = heap_form_tuple(cs->outdesc, values, nulls);
			result = heap_copy_tuple_as_datum(full, cs->outdesc);
			heap_freetuple(full);
			pfree(values);
			pfree(nulls);
		}
		else
			result = heap_copy_tuple_as_datum(tuple, cs->outdesc);
	}
	heap_freetuple(tuple);
	PG_RETURN_DATUM(result);
}

/* ref_exists(ref): does the reference point at a live object? */
Datum
objref_exists(PG_FUNCTION_ARGS)
{
	Relation	rel;
	HeapTuple	tuple = fetch_object(get_fetch_state(fcinfo), PG_GETARG_OBJREF_P(0), &rel);

	if (tuple == NULL)
		PG_RETURN_BOOL(false);
	heap_freetuple(tuple);
	PG_RETURN_BOOL(true);
}

/*
 * Late-bound attribute access: look the attribute up in the object's most
 * specific class.  Returns false (SQL NULL) if the reference dangles, the
 * class has no such attribute, or the attribute is NULL.
 */
static bool
fetch_attribute(FunctionCallInfo fcinfo, const ObjRef *ref, text *attname_text,
				Oid *typid, Datum *value)
{
	Relation	rel;
	TupleDesc	desc;
	HeapTuple	tuple;
	char	   *attname = text_to_cstring(attname_text);
	bool		found = false;

	tuple = fetch_object(get_fetch_state(fcinfo), ref, &rel);
	if (tuple == NULL)
		return false;

	desc = RelationGetDescr(rel);
	for (int i = 0; i < desc->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(desc, i);
		bool		isnull;
		Datum		d;

		if (att->attisdropped || strcmp(NameStr(att->attname), attname) != 0)
			continue;
		d = heap_getattr(tuple, i + 1, desc, &isnull);
		if (!isnull)
		{
			*typid = att->atttypid;
			*value = datumCopy(d, att->attbyval, att->attlen);
			found = true;
		}
		break;
	}
	heap_freetuple(tuple);
	pfree(attname);
	return found;
}

/* ref -> text : follow a reference-valued attribute */
Datum
objref_follow(PG_FUNCTION_ARGS)
{
	Oid			typid;
	Datum		value;

	if (!fetch_attribute(fcinfo, PG_GETARG_OBJREF_P(0), PG_GETARG_TEXT_PP(1),
						 &typid, &value))
		PG_RETURN_NULL();
	if (typid != objects_ref_type_oid())
		ereport(ERROR,
				(errcode(ERRCODE_DATATYPE_MISMATCH),
				 errmsg("attribute \"%s\" is of type %s, not a reference",
						text_to_cstring(PG_GETARG_TEXT_PP(1)),
						format_type_be(typid)),
				 errhint("Use ->> to read a non-reference attribute.")));
	PG_RETURN_DATUM(value);
}

/* ref ->> text : read any attribute as text */
Datum
objref_get_text(PG_FUNCTION_ARGS)
{
	Oid			typid;
	Datum		value;
	Oid			typoutput;
	bool		typisvarlena;

	if (!fetch_attribute(fcinfo, PG_GETARG_OBJREF_P(0), PG_GETARG_TEXT_PP(1),
						 &typid, &value))
		PG_RETURN_NULL();
	getTypeOutputInfo(typid, &typoutput, &typisvarlena);
	PG_RETURN_TEXT_P(cstring_to_text(OidOutputFunctionCall(typoutput, value)));
}

/* to_json(ref): the whole object, as its most specific class */
Datum
objref_to_json(PG_FUNCTION_ARGS)
{
	Relation	rel;
	HeapTuple	tuple = fetch_object(get_fetch_state(fcinfo), PG_GETARG_OBJREF_P(0), &rel);
	Datum		row;

	if (tuple == NULL)
		PG_RETURN_NULL();
	row = heap_copy_tuple_as_datum(tuple, RelationGetDescr(rel));
	heap_freetuple(tuple);
	PG_RETURN_DATUM(DirectFunctionCall1(row_to_json, row));
}

/* self_column(regclass) -> name of the identity column, NULL if not a class */
Datum
objects_self_column(PG_FUNCTION_ARGS)
{
	Relation	rel = try_relation_open(PG_GETARG_OID(0), AccessShareLock);
	ClassInfo  *info;
	Datum		result = (Datum) 0;
	bool		isnull;

	/* like other catalog inspection functions: gone means NULL, not an error */
	if (rel == NULL)
		PG_RETURN_NULL();
	info = objects_class_info(rel);
	isnull = (info->self_attno == 0);
	if (!isnull)
		result = CStringGetDatum(pstrdup(NameStr(TupleDescAttr(RelationGetDescr(rel),
															   info->self_attno - 1)->attname)));
	relation_close(rel, AccessShareLock);
	if (isnull)
		PG_RETURN_NULL();
	PG_RETURN_DATUM(DirectFunctionCall1(namein, result));
}

/* self_index(regclass) -> the unique index serving the identity column */
Datum
objects_self_index(PG_FUNCTION_ARGS)
{
	Relation	rel = try_relation_open(PG_GETARG_OID(0), AccessShareLock);
	Oid			result;

	if (rel == NULL)
		PG_RETURN_NULL();
	result = objects_class_info(rel)->self_index;
	relation_close(rel, AccessShareLock);
	if (!OidIsValid(result))
		PG_RETURN_NULL();
	PG_RETURN_OID(result);
}
