/*
 * classinfo.c
 *
 * Backend-local caches.
 *
 * pg_objects keeps no catalog tables of its own.  Whether a table is a
 * class, which column is its identity and which index serves it are all
 * derived from ordinary catalog state (an inherited CHECK constraint and a
 * unique index), so everything dumps, restores and upgrades with the stock
 * tools.  This file caches those derivations and the inheritance closure,
 * and keeps the caches honest through relcache invalidation.
 */
#include "pg_objects.h"

#include "access/genam.h"
#include "access/htup_details.h"
#include "access/stratnum.h"
#include "access/sysattr.h"
#include "access/table.h"
#include "catalog/namespace.h"
#include "catalog/pg_am.h"
#include "catalog/pg_inherits.h"
#include "catalog/pg_type.h"
#include "nodes/nodeFuncs.h"
#include "parser/parse_func.h"
#include "storage/lmgr.h"
#include "utils/fmgroids.h"
#include "utils/hsearch.h"
#include "utils/inval.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/syscache.h"

/* ---- OIDs of our own SQL objects ---- */

static Oid	cached_ref_type = InvalidOid;
static Oid	cached_is_self_func = InvalidOid;
static Oid	cached_is_of_func = InvalidOid;
static Oid	cached_deref_func = InvalidOid;

/* ---- class cache ---- */

static HTAB *class_hash = NULL;
static bool class_flush_pending = false;

/* ---- inheritance closure cache ---- */

typedef struct InhEntry
{
	Oid			ancestor;		/* hash key */
	int			nmembers;
	Oid		   *members;		/* sorted; includes the ancestor itself */
} InhEntry;

static MemoryContext inh_context = NULL;
static HTAB *inh_hash = NULL;
static bool inh_flush_pending = false;

/* bumped by every invalidation; lets cache builders detect races */
static uint64 inval_counter = 0;
static uint64 generation_counter = 0;

static void
objects_relcache_callback(Datum arg, Oid relid)
{
	inval_counter++;

	/*
	 * Every change of the inheritance tree invalidates the relcache entry of
	 * the child or of the parent, so any invalidation discards the closures.
	 *
	 * Discarding only when the table is a member of a cached closure is not
	 * enough.  A transaction that drops a subclass and then builds a closure
	 * caches one without that subclass; when it rolls back, the invalidation
	 * replayed for the subclass names a table that is in no closure, and the
	 * session would go on believing the subclass is outside its hierarchy:
	 * scopes would refuse its objects, dereferencing would not find them and
	 * the guard would leave references to them dangling.
	 */
	inh_flush_pending = true;

	if (relid == InvalidOid)
	{
		class_flush_pending = true;
		return;
	}
	if (class_hash != NULL)
		(void) hash_search(class_hash, &relid, HASH_REMOVE, NULL);
}

static void
objects_syscache_callback(Datum arg, int cacheid, uint32 hashvalue)
{
	cached_ref_type = InvalidOid;
	cached_is_self_func = InvalidOid;
	cached_is_of_func = InvalidOid;
	cached_deref_func = InvalidOid;
	/* the equality procedure and function OIDs in class entries may be stale */
	class_flush_pending = true;
	inval_counter++;
}

void
objects_cache_init(void)
{
	CacheRegisterRelcacheCallback(objects_relcache_callback, (Datum) 0);
	CacheRegisterSyscacheCallback(PROCOID, objects_syscache_callback, (Datum) 0);
	CacheRegisterSyscacheCallback(TYPEOID, objects_syscache_callback, (Datum) 0);
}

Oid
objects_ref_type_oid(void)
{
	if (!OidIsValid(cached_ref_type))
	{
		Oid			nsp = get_namespace_oid(OBJECTS_SCHEMA, true);

		if (OidIsValid(nsp))
			cached_ref_type = GetSysCacheOid2(TYPENAMENSP, Anum_pg_type_oid,
											  CStringGetDatum("ref"),
											  ObjectIdGetDatum(nsp));
	}
	return cached_ref_type;
}

static Oid
lookup_own_func(const char *name, int nargs, Oid *argtypes)
{
	List	   *qname = list_make2(makeString(OBJECTS_SCHEMA),
								   makeString(pstrdup(name)));

	return LookupFuncName(qname, nargs, argtypes, true);
}

Oid
objects_is_self_func_oid(void)
{
	if (!OidIsValid(cached_is_self_func) && OidIsValid(objects_ref_type_oid()))
	{
		Oid			argtypes[2] = {objects_ref_type_oid(), OIDOID};

		cached_is_self_func = lookup_own_func("ref_is_self", 2, argtypes);
	}
	return cached_is_self_func;
}

Oid
objects_is_of_func_oid(void)
{
	if (!OidIsValid(cached_is_of_func) && OidIsValid(objects_ref_type_oid()))
	{
		Oid			argtypes[2] = {objects_ref_type_oid(), REGCLASSOID};

		cached_is_of_func = lookup_own_func("is_of", 2, argtypes);
	}
	return cached_is_of_func;
}

Oid
objects_deref_func_oid(void)
{
	if (!OidIsValid(cached_deref_func) && OidIsValid(objects_ref_type_oid()))
	{
		Oid			argtypes[2] = {objects_ref_type_oid(), ANYELEMENTOID};

		cached_deref_func = lookup_own_func("deref", 2, argtypes);
	}
	return cached_deref_func;
}

/*
 * Walker: find a call  ref_is_self(<column>, tableoid)  and report the column.
 */
typedef struct FindSelfContext
{
	Oid			funcid;
	AttrNumber	attno;
} FindSelfContext;

static bool
find_self_walker(Node *node, void *context)
{
	FindSelfContext *cxt = (FindSelfContext *) context;

	if (node == NULL)
		return false;
	if (IsA(node, FuncExpr))
	{
		FuncExpr   *fe = (FuncExpr *) node;

		if (fe->funcid == cxt->funcid && list_length(fe->args) == 2)
		{
			Node	   *a1 = (Node *) linitial(fe->args);
			Node	   *a2 = (Node *) lsecond(fe->args);

			if (IsA(a1, Var) && ((Var *) a1)->varattno > 0 &&
				IsA(a2, Var) && ((Var *) a2)->varattno == TableOidAttributeNumber)
			{
				cxt->attno = ((Var *) a1)->varattno;
				return true;
			}
		}
	}
	return expression_tree_walker(node, find_self_walker, context);
}

static void
build_class_info(Relation rel, ClassInfo *info)
{
	Oid			funcid = objects_is_self_func_oid();
	/* read only after the lookup above, which can rebuild the descriptor */
	TupleConstr *constr = RelationGetDescr(rel)->constr;
	List	   *indexes;
	ListCell   *lc;
	MemoryContext parsecxt;
	MemoryContext oldcxt;

	info->relid = RelationGetRelid(rel);
	info->self_attno = 0;
	info->self_index = InvalidOid;
	info->eq_proc = InvalidOid;

	if (rel->rd_rel->relkind != RELKIND_RELATION || !OidIsValid(funcid) ||
		constr == NULL)
		return;

	/*
	 * The parsed constraints are of no use afterwards, and the caller's
	 * context may live as long as its query, which may get here many times.
	 */
	parsecxt = AllocSetContextCreate(CurrentMemoryContext, "pg_objects class info build",
									 ALLOCSET_SMALL_SIZES);
	oldcxt = MemoryContextSwitchTo(parsecxt);
	for (int i = 0; i < constr->num_check && info->self_attno == 0; i++)
	{
		FindSelfContext cxt = {funcid, 0};
		Node	   *expr;

		/* a constraint not (yet) enforced guarantees nothing */
		if (!constr->check[i].ccvalid)
			continue;
#if PG_VERSION_NUM >= 180000
		if (!constr->check[i].ccenforced)
			continue;
#endif
		/* cheap pre-filter before paying for stringToNode */
		if (strstr(constr->check[i].ccbin, "FUNCEXPR") == NULL)
			continue;
		expr = stringToNode(constr->check[i].ccbin);
		if (find_self_walker(expr, &cxt))
			info->self_attno = cxt.attno;
	}
	MemoryContextSwitchTo(oldcxt);
	MemoryContextDelete(parsecxt);
	if (info->self_attno == 0)
		return;

	indexes = RelationGetIndexList(rel);
	foreach(lc, indexes)
	{
		Oid			indexoid = lfirst_oid(lc);
		Relation	idx = index_open(indexoid, AccessShareLock);
		Form_pg_index ind = idx->rd_index;

		if (ind->indisunique && ind->indisvalid && ind->indisready &&
			ind->indislive && ind->indimmediate &&
			ind->indnkeyatts == 1 && ind->indkey.values[0] == info->self_attno &&
			idx->rd_rel->relam == BTREE_AM_OID &&
			heap_attisnull(idx->rd_indextuple, Anum_pg_index_indpred, NULL) &&
			heap_attisnull(idx->rd_indextuple, Anum_pg_index_indexprs, NULL))
		{
			Oid			opr = get_opfamily_member(idx->rd_opfamily[0],
												  idx->rd_opcintype[0],
												  idx->rd_opcintype[0],
												  BTEqualStrategyNumber);

			if (OidIsValid(opr))
			{
				info->self_index = indexoid;
				info->eq_proc = get_opcode(opr);
			}
		}
		index_close(idx, AccessShareLock);
		if (OidIsValid(info->self_index))
			break;
	}
	list_free(indexes);
}

/*
 * Return what we know about an open relation.  The result is a copy; it
 * stays meaningful for as long as the caller holds its lock on the relation.
 */
static void objects_class_info_fill(Relation rel, ClassInfo *result);

ClassInfo *
objects_class_info(Relation rel)
{
	ClassInfo  *result = (ClassInfo *) palloc(sizeof(ClassInfo));

	objects_class_info_fill(rel, result);
	return result;
}

/* Just the generation: a cheap way to learn whether cached state is stale. */
/* Changes with every invalidation of any relation's catalog entries. */
uint64
objects_invalidations(void)
{
	return inval_counter;
}

uint64
objects_class_generation(Relation rel)
{
	ClassInfo	info;

	objects_class_info_fill(rel, &info);
	return info.generation;
}

static void
objects_class_info_fill(Relation rel, ClassInfo *result)
{
	Oid			relid = RelationGetRelid(rel);
	ClassInfo  *entry;
	ClassInfo	built;

	for (;;)
	{
		uint64		start;
		bool		found;

		if (class_hash != NULL && class_flush_pending)
		{
			hash_destroy(class_hash);
			class_hash = NULL;
		}
		if (class_hash == NULL)
		{
			HASHCTL		ctl;

			ctl.keysize = sizeof(Oid);
			ctl.entrysize = sizeof(ClassInfo);
			ctl.hcxt = CacheMemoryContext;
			class_hash = hash_create("pg_objects class cache", 64, &ctl,
									 HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
			class_flush_pending = false;
		}

		entry = (ClassInfo *) hash_search(class_hash, &relid, HASH_FIND, NULL);
		if (entry != NULL)
		{
			*result = *entry;
			return;
		}

		start = inval_counter;
		build_class_info(rel, &built);
		built.generation = ++generation_counter;
		if (start != inval_counter)
		{
			/*
			 * Raced with an invalidation.  What we read is still right for
			 * the relation as the caller has it open, so answer with it, but
			 * do not cache it.  (Retrying instead would never end when every
			 * catalog access invalidates, as under debug_discard_caches.)
			 */
			*result = built;
			return;
		}

		entry = (ClassInfo *) hash_search(class_hash, &relid, HASH_ENTER, &found);
		*entry = built;
		*result = built;
		return;
	}
}

/*
 * A table and all its inheritance descendants, without locking any of them.
 *
 * PostgreSQL's find_all_inheritors() looks every table up in the system
 * cache along the way and fails with an internal error if one of them is
 * dropped concurrently - which, without locks, can happen at any time.  This
 * reads pg_inherits only.  A table that is being dropped may still be in the
 * result; callers must cope with members that no longer exist.
 */
List *
objects_all_inheritors(Oid relid)
{
	List	   *result = list_make1_oid(relid);
	Relation	inh = table_open(InheritsRelationId, AccessShareLock);
	ListCell   *lc;

	/* the list grows while it is walked; foreach copes with appending */
	foreach(lc, result)
	{
		ScanKeyData key;
		SysScanDesc scan;
		HeapTuple	tup;

		ScanKeyInit(&key, Anum_pg_inherits_inhparent, BTEqualStrategyNumber,
					F_OIDEQ, ObjectIdGetDatum(lfirst_oid(lc)));
		scan = systable_beginscan(inh, InheritsParentIndexId, true, NULL, 1, &key);
		while (HeapTupleIsValid(tup = systable_getnext(scan)))
			result = list_append_unique_oid(result,
											((Form_pg_inherits) GETSTRUCT(tup))->inhrelid);
		systable_endscan(scan);
	}
	table_close(inh, AccessShareLock);
	return result;
}

static int
oid_cmp_qsort(const void *a, const void *b)
{
	Oid			oa = *(const Oid *) a;
	Oid			ob = *(const Oid *) b;

	return (oa > ob) - (oa < ob);
}

/*
 * Is relid the same table as ancestor, or one of its inheritance descendants?
 */
bool
objects_is_subclass(Oid relid, Oid ancestor)
{
	bool		accepted = false;

	if (relid == ancestor)
		return true;

	for (;;)
	{
		InhEntry   *entry;
		uint64		start;
		List	   *all;
		ListCell   *lc;
		Oid		   *members;
		int			n;
		bool		found;

		if (inh_flush_pending && inh_context != NULL)
		{
			MemoryContextDelete(inh_context);
			inh_context = NULL;
			inh_hash = NULL;
		}
		if (inh_context == NULL)
		{
			HASHCTL		ctl;

			/*
			 * Should creating the table fail, the next call finds the flag
			 * set and starts over instead of using a half-made cache.
			 */
			inh_flush_pending = true;
			inh_context = AllocSetContextCreate(CacheMemoryContext,
												"pg_objects inheritance cache",
												ALLOCSET_SMALL_SIZES);
			ctl.keysize = sizeof(Oid);
			ctl.entrysize = sizeof(InhEntry);
			ctl.hcxt = inh_context;
			inh_hash = hash_create("pg_objects inheritance closures", 32, &ctl,
								   HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
			inh_flush_pending = false;
		}

		entry = (InhEntry *) hash_search(inh_hash, &ancestor, HASH_FIND, NULL);
		if (entry != NULL)
		{
			if (bsearch(&relid, entry->members, entry->nmembers,
						sizeof(Oid), oid_cmp_qsort) != NULL)
				return true;

			/*
			 * "No" may be out of date: a transaction that already holds its
			 * locks absorbs no invalidations, and a subclass committed since
			 * (with objects other rows now refer to) would be missed.  Take
			 * in what is pending, once, and look again if it concerns us.
			 */
			if (!accepted)
			{
				accepted = true;
				AcceptInvalidationMessages();
				if (inh_flush_pending)
					continue;
			}
			return false;
		}

		start = inval_counter;
		all = objects_all_inheritors(ancestor);
		if (start != inval_counter)
		{
			/* raced with an invalidation: answer, but do not cache */
			bool		member = list_member_oid(all, relid);

			list_free(all);
			return member;
		}

		n = list_length(all);
		members = (Oid *) MemoryContextAlloc(inh_context, sizeof(Oid) * n);
		n = 0;
		foreach(lc, all)
			members[n++] = lfirst_oid(lc);
		list_free(all);
		qsort(members, n, sizeof(Oid), oid_cmp_qsort);

		entry = (InhEntry *) hash_search(inh_hash, &ancestor, HASH_ENTER, &found);
		entry->nmembers = n;
		entry->members = members;
		/* loop once more to answer from the cache */
	}
}
