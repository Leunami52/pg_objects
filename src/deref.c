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
 *     because of our cache).  While a command that rewrites tables or
 *     indexes is running, they are not kept in the first place.
 *   - Heavyweight locks are taken under the owner of the current
 *     (sub)transaction, the one whose end also ends the scan.  The caller's
 *     alone would not do: a cursor's owner lets go of its locks when the
 *     cursor fails, while the scan may belong to a call site that lives on.
 *   - A scan of a running query is as good as one of the query's own: an
 *     open cursor that is used in a subtransaction keeps it when that is
 *     rolled back.  So its locks are taken under the query's owner as well.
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
#include "optimizer/optimizer.h"
#include "rewrite/rewriteHandler.h"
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
	MemoryContext cxt;			/* of the call site; tells whose query it is */
	bool		of_query;		/* there was one when it was opened */
	Oid			relid;
	uint64		generation;		/* of the ClassInfo the scan was built from */
	Oid			userid;			/* whose privileges were checked ... */
	uint64		checked;		/* ... and as of which invalidation */
	Oid			eq_proc;
	SubTransactionId subid;
	ResourceOwner owner;
	Relation	rel;
	Relation	idx;
	IndexScanDesc scan;
	TupleTableSlot *slot;
} ScanCache;

#define FETCH_SCAN_SLOTS 4

/* How to compute the virtual generated columns of one table's rows. */
typedef struct VirtualState
{
	MemoryContext cxt;			/* holds all of the below; NULL if unused */
	Oid			relid;
	uint64		generation;
	TupleTableSlot *slot;
	ExprContext *econtext;
	ExprState **exprs;			/* per attribute; NULL if not virtual */
} VirtualState;

typedef struct FetchState
{
	MemoryContext mcxt;
	MemoryContextCallback callback;
	Oid			declared;		/* class named by a cast, if any */
	int			next_victim;
	ScanCache	scans[FETCH_SCAN_SLOTS];
	int			next_virtual;
	VirtualState virtuals[FETCH_SCAN_SLOTS];
} FetchState;

static dlist_head live_scans = DLIST_STATIC_INIT(live_scans);
static ProcessUtility_hook_type prev_ProcessUtility = NULL;
static ExecutorStart_hook_type prev_ExecutorStart = NULL;

/* are we inside a command that rewrites or checks tables or indexes? */
static bool in_table_command = false;

/*
 * The queries that are running right now, innermost last, by their executor
 * memory contexts.  A call site that lives in one of them belongs to a query
 * in progress; anything else (a PL/pgSQL expression, say) is merely cached.
 * An entry goes when its context goes, which happens however the query ends:
 * one that failed never reaches ExecutorEnd.  But the context of a cursor
 * that failed stays until the cursor is closed; see live_queries_subabort().
 */
typedef struct LiveQuery
{
	MemoryContext cxt;
	Portal		portal;			/* that runs it, itself or further out */
	SubTransactionId subid;		/* in which it was started */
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
live_query_reset_callback(void *arg)
{
	MemoryContext cxt = (MemoryContext) arg;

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

static void
live_query_add(MemoryContext cxt)
{
	MemoryContextCallback *callback;

	if (n_live_queries >= max_live_queries)
	{
		/* the new size counts only once the memory is there */
		int			newmax = (max_live_queries == 0) ? 16 : max_live_queries * 2;

		live_queries = (live_queries == NULL) ?
			MemoryContextAlloc(TopMemoryContext, sizeof(LiveQuery) * newmax) :
			repalloc(live_queries, sizeof(LiveQuery) * newmax);
		max_live_queries = newmax;
	}
	callback = (MemoryContextCallback *) MemoryContextAlloc(cxt, sizeof(MemoryContextCallback));
	callback->func = live_query_reset_callback;
	callback->arg = cxt;
	MemoryContextRegisterResetCallback(cxt, callback);
	live_queries[n_live_queries].cxt = cxt;
	live_queries[n_live_queries].portal = ActivePortal;
	live_queries[n_live_queries].subid = GetCurrentSubTransactionId();
	n_live_queries++;
}

/*
 * A subtransaction has been rolled back.  With it went the queries started in
 * it, and any older cursor that failed in it: PostgreSQL has marked that one
 * and released its locks, but keeps its memory.  (An entry from before the
 * subtransaction has a portal that still exists: it would have taken the
 * entry with it, or, where the entry is a query further in, is what we are
 * running under.)
 */
static void
live_queries_subabort(SubTransactionId subid)
{
	int			kept = 0;

	for (int i = 0; i < n_live_queries; i++)
	{
		LiveQuery  *q = &live_queries[i];

		if (q->subid == subid ||
			(q->portal != NULL && q->portal->status == PORTAL_FAILED))
			continue;
		live_queries[kept++] = *q;
	}
	n_live_queries = kept;
}

static void
objects_ExecutorStart(QueryDesc *queryDesc, int eflags)
{
	if (prev_ExecutorStart)
		prev_ExecutorStart(queryDesc, eflags);
	else
		standard_ExecutorStart(queryDesc, eflags);

	if (queryDesc->estate != NULL)
		live_query_add(queryDesc->estate->es_query_cxt);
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
void
objects_release_idle_scans(void)
{
	dlist_mutable_iter iter;

	dlist_foreach_modify(iter, &live_scans)
	{
		ScanCache  *sc = dlist_container(ScanCache, node, iter.cur);

		if (!query_is_live(sc->cxt))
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
	/*
	 * On every event: before the end of the transaction, while everything
	 * can still be released in order; and at the end, for what some other
	 * callback may have dereferenced in between.  The memory of these scans
	 * is about to go away with its context.
	 */
	release_all_scans(false);
	n_live_queries = 0;
}

/* Was the relation, or the file it is in now, made in this subtransaction? */
static bool
storage_is_from(Relation rel, SubTransactionId subid)
{
	return rel->rd_createSubid == subid ||
		rel->rd_newRelfilelocatorSubid == subid ||
		rel->rd_firstRelfilelocatorSubid == subid;
}

static void
objects_subxact_callback(SubXactEvent event, SubTransactionId mySubid,
						 SubTransactionId parentSubid, void *arg)
{
	dlist_mutable_iter iter;

	if (event != SUBXACT_EVENT_ABORT_SUB && event != SUBXACT_EVENT_COMMIT_SUB)
		return;
	if (event == SUBXACT_EVENT_ABORT_SUB)
		live_queries_subabort(mySubid);
	else
	{
		for (int i = 0; i < n_live_queries; i++)
			if (live_queries[i].subid == mySubid)
				live_queries[i].subid = parentSubid;
	}
	dlist_foreach_modify(iter, &live_scans)
	{
		ScanCache  *sc = dlist_container(ScanCache, node, iter.cur);

		if (event == SUBXACT_EVENT_COMMIT_SUB)
		{
			if (sc->subid == mySubid)
				sc->subid = parentSubid;
			continue;
		}

		/*
		 * The scan of a cursor from before the subtransaction stays, unless
		 * the table or index, or its file, is itself undone.  Everything else opened in
		 * the subtransaction goes, and so does what belongs to a cursor that
		 * has failed.  The call site's memory may live on (a PL/pgSQL loop
		 * with an exception block), so end the scan properly rather than
		 * leak it - unless the error struck in the middle of a probe.
		 */
		if (query_is_live(sc->cxt))
		{
			if (sc->subid != mySubid)
				continue;
			if (!sc->busy && !storage_is_from(sc->rel, mySubid) &&
				!storage_is_from(sc->idx, mySubid))
			{
				sc->subid = parentSubid;
				continue;
			}
		}
		else if (sc->subid != mySubid && !sc->of_query)
			continue;
		scan_release(sc, true);
	}
}

/*
 * ALTER TABLE cls NO INHERIT parent: the table would keep its objects, but
 * references scoped to the class it leaves would no longer cover them, and
 * the class's keys would no longer bind it.  (The objects_adopt event
 * trigger does the same in sessions that have not loaded this library.)  A
 * parent that is not a class may be left.
 */
static void
refuse_leaving_hierarchy(AlterTableStmt *stmt)
{
	ListCell   *lc;
	bool		found = false;
	bool		found_class = false;
	Oid			relid;
	Relation	rel;

	foreach(lc, stmt->cmds)
	{
		AlterTableCmd *cmd = lfirst_node(AlterTableCmd, lc);
		Relation	parent;

		if (cmd->subtype != AT_DropInherit || !IsA(cmd->def, RangeVar))
			continue;
		found = true;
		relid = RangeVarGetRelid((RangeVar *) cmd->def, NoLock, true);
		parent = OidIsValid(relid) ? try_relation_open(relid, AccessShareLock) : NULL;
		if (parent == NULL)
			continue;
		if (objects_class_info(parent)->self_attno != 0)
			found_class = true;
		relation_close(parent, AccessShareLock);
	}
	if (!found || stmt->relation == NULL)
		return;
	relid = RangeVarGetRelid(stmt->relation, NoLock, true);
	if (!OidIsValid(relid) || get_rel_relkind(relid) != RELKIND_RELATION)
		return;
	rel = try_table_open(relid, AccessShareLock);
	if (rel == NULL)
		return;
	if (found_class && objects_class_info(rel)->self_attno != 0)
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
	bool		save = in_table_command;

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
			objects_release_idle_scans();
			break;
	}

	/*
	 * These go over tables in several steps, and look between them whether
	 * the table is in use: by a function that a constraint or an index calls
	 * for every row, say, and that dereferences.
	 */
	switch (nodeTag(pstmt->utilityStmt))
	{
		case T_AlterTableStmt:
		case T_IndexStmt:
		case T_ReindexStmt:
		case T_VacuumStmt:
#if PG_VERSION_NUM >= 190000
		case T_RepackStmt:
#else
		case T_ClusterStmt:
#endif
			in_table_command = true;
			break;
		default:
			break;
	}
	PG_TRY();
	{
		if (prev_ProcessUtility)
			prev_ProcessUtility(pstmt, queryString, readOnlyTree, context,
								params, queryEnv, dest, qc);
		else
			standard_ProcessUtility(pstmt, queryString, readOnlyTree, context,
									params, queryEnv, dest, qc);
	}
	PG_FINALLY();
	{
		in_table_command = save;
	}
	PG_END_TRY();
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
 * Lock a relation for as long as a scan opened now can live (see the rules at
 * the top).  Returns false if it does not exist.
 */
static bool
lock_for_scan(Oid relid, ResourceOwner query_owner)
{
	ResourceOwner save = CurrentResourceOwner;
	bool		exists;

	CurrentResourceOwner = CurTransactionResourceOwner;
	PG_TRY();
	{
		LockRelationOid(relid, AccessShareLock);
		exists = SearchSysCacheExists1(RELOID, ObjectIdGetDatum(relid));
		if (!exists)
			UnlockRelationOid(relid, AccessShareLock);
		else if (query_owner != NULL && query_owner != CurTransactionResourceOwner)
		{
			CurrentResourceOwner = query_owner;
			LockRelationOid(relid, AccessShareLock);
		}
	}
	PG_FINALLY();
	{
		CurrentResourceOwner = save;
	}
	PG_END_TRY();
	return exists;
}

#if PG_VERSION_NUM >= 190000
#define SCAN_FLAGS	SO_NONE
#endif

/*
 * Open a scan on the class table relid.  Returns false if the table does
 * not exist or is not a class.
 */
static bool
scan_open(FetchState *fs, ScanCache *sc, Oid relid)
{
	ResourceOwner owner;
	ResourceOwner save = CurrentResourceOwner;
	ResourceOwner query_owner;
	MemoryContext oldcxt;
	ClassInfo  *info;
	uint64		checked = objects_invalidations();
	volatile bool ok = false;

	Assert(!sc->open);

	/* a query that was started before this library was loaded */
	if (!query_is_live(fs->mcxt) &&
		ActivePortal != NULL && ActivePortal->queryDesc != NULL &&
		ActivePortal->queryDesc->estate != NULL &&
		ActivePortal->queryDesc->estate->es_query_cxt == fs->mcxt)
		live_query_add(fs->mcxt);
	query_owner = query_is_live(fs->mcxt) ? save : NULL;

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

	if (!lock_for_scan(relid, query_owner))
		return false;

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

			/* cannot be gone: dropping it takes a stronger lock on the table */
			if (!lock_for_scan(info->self_index, query_owner))
				elog(ERROR, "identity index %u of table \"%s\" does not exist",
					 info->self_index, RelationGetRelationName(sc->rel));

			sc->idx = index_open(info->self_index, NoLock);
			sc->slot = table_slot_create(sc->rel, NULL);
#if PG_VERSION_NUM >= 190000
			sc->scan = index_beginscan(sc->rel, sc->idx, GetActiveSnapshot(),
									   NULL, 1, 0, SCAN_FLAGS);
#elif PG_VERSION_NUM >= 180000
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
			sc->checked = checked;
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
	sc->cxt = fs->mcxt;
	sc->of_query = query_is_live(fs->mcxt);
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

	/* what a function evaluated outside of any query would run into */
	if (!ActiveSnapshotSet())
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("cannot follow a reference without an active snapshot")));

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
		else if (!sc->rel->rd_isvalid || !sc->idx->rd_isvalid)
		{
			/*
			 * News that came at the end of a subtransaction is only noted
			 * there; opening the relations again takes it in.
			 */
			scan_release(sc, true);
			sc = NULL;
		}
		else if (objects_class_generation(sc->rel) != sc->generation)
		{
			scan_release(sc, true);
			sc = NULL;
		}
		else if (sc->userid != GetUserId() || sc->checked != objects_invalidations())
		{
			/* the class the cast names may have changed, not only this one */
			uint64		checked = objects_invalidations();

			check_read_permission(sc->rel, fs->declared);
			sc->userid = GetUserId();
			sc->checked = checked;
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
#if PG_VERSION_NUM >= 190000
	/* since PostgreSQL 19 a rescan keeps the table's page pinned */
	table_index_fetch_end(sc->scan->xs_heapfetch);
	sc->scan->xs_heapfetch = NULL;
	sc->scan->xs_heapfetch = table_index_fetch_begin(sc->rel, SCAN_FLAGS);
#endif
	(void) MemoryContextSwitchTo(callercxt);
	sc->busy = false;

	*rel_out = sc->rel;
	return tuple;
}

/*
 * To be called when the caller of fetch_object() needs the table no longer.
 * See objects_ProcessUtility() for why nothing is kept open then.
 */
static void
fetch_done(FetchState *fs)
{
	if (!in_table_command || query_is_live(fs->mcxt))
		return;
	for (int i = 0; i < FETCH_SCAN_SLOTS; i++)
		scan_release(&fs->scans[i], true);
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

/* ---- virtual generated columns ---- */

#if PG_VERSION_NUM >= 180000
static bool
has_virtual_columns(TupleDesc desc)
{
	return desc->constr != NULL && desc->constr->has_generated_virtual;
}
#endif

/* Is there anything to compute for who wants this attribute (0: the row)? */
static bool
needs_virtual_columns(TupleDesc desc, AttrNumber only)
{
#if PG_VERSION_NUM >= 180000
	return has_virtual_columns(desc) &&
		(only <= 0 || only > desc->natts ||
		 TupleDescAttr(desc, only - 1)->attgenerated == ATTRIBUTE_GENERATED_VIRTUAL);
#else
	return false;
#endif
}

/*
 * A row has no value stored for a virtual generated column (PostgreSQL 18
 * and later); queries have it computed because the rewriter puts the
 * expression in its place, which nobody does for the rows we fetch.
 *
 * Takes a palloc'd row laid out as rel's and returns another with the
 * columns filled in by rel's expressions; frees the one given.  If only one
 * column is of interest ("only", else 0), no other is computed: its
 * expression may fail, which must not matter to who does not ask for it.
 * For an object
 * dereferenced as a superclass, rel is that superclass: like a query on it,
 * which applies the expressions of the table it names to the rows of all its
 * children.  (The expressions can use built-in functions only, so it does
 * not matter as whom they are evaluated.)
 */
static HeapTuple
compute_virtual_columns(FetchState *fs, Relation rel, HeapTuple tuple, AttrNumber only)
{
#if PG_VERSION_NUM >= 180000
	TupleDesc	desc = RelationGetDescr(rel);
	Oid			relid = RelationGetRelid(rel);
	uint64		generation;
	VirtualState *vs = NULL;
	Datum	   *values;
	bool	   *nulls;
	HeapTuple	result;

	if (!has_virtual_columns(desc))
		return tuple;
	generation = objects_class_generation(rel);
	desc = RelationGetDescr(rel);

	for (int i = 0; i < FETCH_SCAN_SLOTS; i++)
		if (fs->virtuals[i].cxt != NULL && fs->virtuals[i].relid == relid)
			vs = &fs->virtuals[i];
	if (vs == NULL)
	{
		vs = &fs->virtuals[fs->next_virtual];
		fs->next_virtual = (fs->next_virtual + 1) % FETCH_SCAN_SLOTS;
	}
	if (vs->cxt != NULL && (vs->relid != relid || vs->generation != generation))
	{
		MemoryContext old = vs->cxt;

		vs->cxt = NULL;
		MemoryContextDelete(old);
	}
	if (vs->cxt == NULL)
	{
		/* goes with the caller's context should an expression fail to build */
		MemoryContext cxt = AllocSetContextCreate(CurrentMemoryContext, "pg_objects virtual columns",
												  ALLOCSET_SMALL_SIZES);
		MemoryContext oldcxt = MemoryContextSwitchTo(cxt);

		/* our own copy of the descriptor, so that the slot pins nothing */
		vs->slot = MakeSingleTupleTableSlot(CreateTupleDescCopyConstr(desc),
											&TTSOpsHeapTuple);
		vs->econtext = CreateStandaloneExprContext();
		vs->exprs = (ExprState **) palloc0(sizeof(ExprState *) * desc->natts);
		for (int i = 0; i < desc->natts; i++)
		{
			Form_pg_attribute att = TupleDescAttr(desc, i);

			if (!att->attisdropped && att->attgenerated == ATTRIBUTE_GENERATED_VIRTUAL)
				vs->exprs[i] = ExecInitExpr(expression_planner((Expr *)
															   build_generation_expression(rel, i + 1)),
											NULL);
		}
		MemoryContextSwitchTo(oldcxt);
		vs->relid = relid;
		vs->generation = generation;
		MemoryContextSetParent(cxt, fs->mcxt);
		vs->cxt = cxt;
	}

	values = (Datum *) palloc(sizeof(Datum) * desc->natts);
	nulls = (bool *) palloc(sizeof(bool) * desc->natts);
	heap_deform_tuple(tuple, desc, values, nulls);
	ExecStoreHeapTuple(tuple, vs->slot, false);
	vs->econtext->ecxt_scantuple = vs->slot;
	for (int i = 0; i < desc->natts; i++)
		if (vs->exprs[i] != NULL && (only == 0 || only == i + 1))
			values[i] = ExecEvalExprSwitchContext(vs->exprs[i], vs->econtext, &nulls[i]);
	result = heap_form_tuple(desc, values, nulls);
	result->t_self = tuple->t_self;
	result->t_tableOid = tuple->t_tableOid;
	ExecClearTuple(vs->slot);
	ResetExprContext(vs->econtext);
	pfree(values);
	pfree(nulls);
	heap_freetuple(tuple);
	return result;
#else
	return tuple;
#endif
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
	AttrNumber	only;			/* the one attribute the caller wants, or 0 */
	int			next_slot;
	DerefClassState cls[DEREF_CLASS_SLOTS];
} DerefState;

/*
 * Which attribute of the row is wanted, if the planner hook has found out?
 * It says so in the type modifier of the NULL that names the class.
 */
static AttrNumber
wanted_attribute(FmgrInfo *flinfo)
{
	FuncExpr   *call = (FuncExpr *) flinfo->fn_expr;
	Const	   *model;

	if (call == NULL || !IsA(call, FuncExpr) || list_length(call->args) != 2 ||
		!IsA(lsecond(call->args), Const))
		return 0;
	model = lsecond_node(Const, call->args);
	if (model->consttypmod <= 0 || model->consttypmod > MaxAttrNumber)
		return 0;
	return (AttrNumber) model->consttypmod;
}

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
	HeapTuple	converted = NULL;
	DerefClassState *cs = NULL;
	TupleDesc	indesc;
	TupleDesc	outdesc;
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
		state->only = wanted_attribute(fcinfo->flinfo);
		fcinfo->flinfo->fn_extra = state;
	}

	if (PG_ARGISNULL(0))
		PG_RETURN_NULL();
	ref = PG_GETARG_OBJREF_P(0);

	if (!objects_is_subclass(ref->relid, state->target_relid))
		PG_RETURN_NULL();
	tuple = fetch_object(&state->fetch, ref, &rel);
	if (tuple == NULL)
	{
		fetch_done(&state->fetch);
		PG_RETURN_NULL();
	}

	indesc = RelationGetDescr(rel);
	if (ref->relid == state->target_relid)
		outdesc = indesc;
	else
	{
		cs = deref_class_state(state, rel, objects_class_generation(rel));
		indesc = RelationGetDescr(rel);
		outdesc = cs->outdesc;
	}

	if (cs != NULL && cs->map != NULL)
		converted = execute_attr_map_tuple(tuple, cs->map);
	else if (HeapTupleHeaderGetNatts(tuple->t_data) < indesc->natts)
	{
		/*
		 * Same layout, but the stored tuple is short of columns that were
		 * added later with a default.  Only the descriptor of the table it is
		 * from knows those defaults: a superclass's may not have any, and
		 * where the row ends up as a stored value, nobody asks.
		 */
		Datum	   *values = (Datum *) palloc(sizeof(Datum) * indesc->natts);
		bool	   *nulls = (bool *) palloc(sizeof(bool) * indesc->natts);

		heap_deform_tuple(tuple, indesc, values, nulls);
		converted = heap_form_tuple(outdesc, values, nulls);
		pfree(values);
		pfree(nulls);
	}
	if (converted != NULL)
	{
		converted->t_tableOid = tuple->t_tableOid;
		heap_freetuple(tuple);
		tuple = converted;
	}

	if (needs_virtual_columns(outdesc, state->only))
	{
		if (cs == NULL)
			tuple = compute_virtual_columns(&state->fetch, rel, tuple, state->only);
		else
		{
			Relation	target = table_open(state->target_relid, AccessShareLock);

			tuple = compute_virtual_columns(&state->fetch, target, tuple, state->only);
			table_close(target, NoLock);
		}
	}
	result = heap_copy_tuple_as_datum(tuple, outdesc);
	heap_freetuple(tuple);
	fetch_done(&state->fetch);
	PG_RETURN_DATUM(result);
}

/* ref_exists(ref): does the reference point at a live object? */
Datum
objref_exists(PG_FUNCTION_ARGS)
{
	Relation	rel;
	HeapTuple	tuple = fetch_object(get_fetch_state(fcinfo), PG_GETARG_OBJREF_P(0), &rel);

	fetch_done(get_fetch_state(fcinfo));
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
	{
		fetch_done(get_fetch_state(fcinfo));
		return false;
	}

	desc = RelationGetDescr(rel);
	for (int i = 0; i < desc->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(desc, i);
		bool		isnull;
		Datum		d;

		if (att->attisdropped || strcmp(NameStr(att->attname), attname) != 0)
			continue;
#if PG_VERSION_NUM >= 180000
		if (att->attgenerated == ATTRIBUTE_GENERATED_VIRTUAL)
		{
			tuple = compute_virtual_columns((FetchState *) fcinfo->flinfo->fn_extra, rel, tuple, i + 1);
			desc = RelationGetDescr(rel);
			att = TupleDescAttr(desc, i);
		}
#endif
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
	fetch_done(get_fetch_state(fcinfo));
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
	{
		fetch_done(get_fetch_state(fcinfo));
		PG_RETURN_NULL();
	}
	tuple = compute_virtual_columns(get_fetch_state(fcinfo), rel, tuple, 0);
	row = heap_copy_tuple_as_datum(tuple, RelationGetDescr(rel));
	heap_freetuple(tuple);
	fetch_done(get_fetch_state(fcinfo));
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
