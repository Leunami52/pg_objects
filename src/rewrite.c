/*
 * rewrite.c
 *
 * Cost-based choice between dereferencing and joining.
 *
 * A dereference such as  (o.customer::person).name  is evaluated per row as
 * an index probe.  That is ideal when few rows are dereferenced, and it is
 * the only way to reach an object of a large hierarchy with a single probe.
 * When most of a table is dereferenced, though, a hash or merge join against
 * the class is several times cheaper.
 *
 * The two forms are equivalent: identities are unique across a hierarchy, so
 *
 *		SELECT (o.customer::person).name FROM orders o
 *
 * means exactly
 *
 *		SELECT p.name FROM orders o LEFT JOIN person p ON p.self = o.customer
 *
 * (person standing for the class and all its subclasses).  This planner hook
 * builds the second form from the first, plans both, and keeps the cheaper
 * plan.  Path expressions over several references become a chain of joins.
 */
#include "pg_objects.h"

#include "access/htup_details.h"
#include "access/sysattr.h"
#include "access/table.h"
#include "catalog/namespace.h"
#include "catalog/pg_cast.h"
#include "catalog/pg_inherits.h"
#include "miscadmin.h"
#include "utils/acl.h"
#include "catalog/pg_class.h"
#include "catalog/pg_operator.h"
#include "catalog/pg_type.h"
#include "nodes/makefuncs.h"
#include "nodes/nodeFuncs.h"
#include "optimizer/optimizer.h"
#include "optimizer/planner.h"
#include "parser/parse_node.h"
#include "parser/parse_oper.h"
#include "parser/parse_relation.h"
#include "parser/parsetree.h"
#include "utils/guc.h"
#include "utils/lsyscache.h"
#include "utils/rel.h"
#include "utils/syscache.h"

static bool class_is_joinable(Relation rel);

typedef enum DerefJoinMode
{
	DEREF_JOIN_OFF,
	DEREF_JOIN_AUTO,
	DEREF_JOIN_ON,
} DerefJoinMode;

static const struct config_enum_entry deref_join_options[] = {
	{"off", DEREF_JOIN_OFF, false},
	{"auto", DEREF_JOIN_AUTO, false},
	{"on", DEREF_JOIN_ON, false},
	{NULL, 0, false}
};

static int	deref_join_mode = DEREF_JOIN_AUTO;
static planner_hook_type prev_planner_hook = NULL;

/* One join added on behalf of a dereference. */
typedef struct DerefJoin
{
	Node	   *ref_expr;		/* the reference being followed */
	Oid			relid;			/* the class it is followed into */
	int			rti;			/* range table index of the class */
	int			joinrti;		/* range table index of the join */
} DerefJoin;

typedef struct RewriteContext
{
	Query	   *query;
	int			group_rti;		/* index of the RTE_GROUP entry, or 0 */
	List	   *joins;			/* of DerefJoin */
	Oid			reftype;
	Oid			deref_func;
	Oid			eq_opr;
} RewriteContext;

/*
 * Is the node a dereference?  Recognizes both deref(x, NULL::cls) and the
 * per-class cast function behind x::cls.
 */
static bool
is_deref_call(Node *node, RewriteContext *cxt, Node **ref_expr, Oid *relid)
{
	FuncExpr   *fe;
	Oid			typrelid;

	if (node == NULL || !IsA(node, FuncExpr))
		return false;
	fe = (FuncExpr *) node;
	if (fe->funcretset || fe->args == NIL)
		return false;
	if (exprType((Node *) linitial(fe->args)) != cxt->reftype)
		return false;

	if (fe->funcid == cxt->deref_func)
	{
		if (list_length(fe->args) != 2)
			return false;
	}
	else
	{
		HeapTuple	tup;
		bool		is_cast;

		if (list_length(fe->args) != 1)
			return false;
		tup = SearchSysCache2(CASTSOURCETARGET,
							  ObjectIdGetDatum(cxt->reftype),
							  ObjectIdGetDatum(fe->funcresulttype));
		if (!HeapTupleIsValid(tup))
			return false;
		is_cast = (((Form_pg_cast) GETSTRUCT(tup))->castfunc == fe->funcid);
		ReleaseSysCache(tup);
		if (!is_cast)
			return false;
	}

	typrelid = get_typ_typrelid(fe->funcresulttype);
	if (!OidIsValid(typrelid) || get_rel_relkind(typrelid) != RELKIND_RELATION)
		return false;
	*ref_expr = (Node *) linitial(fe->args);
	*relid = typrelid;
	return true;
}

/*
 * May the reference expression be evaluated as a join condition?  It must
 * be a plain function of this query level's rows.
 */
typedef struct JoinableContext
{
	int			group_rti;
	bool		has_var;
} JoinableContext;

static bool
not_joinable_walker(Node *node, void *context)
{
	JoinableContext *jc = (JoinableContext *) context;

	if (node == NULL)
		return false;
	switch (nodeTag(node))
	{
		case T_Var:
			{
				Var		   *var = (Var *) node;

				if (var->varlevelsup != 0 || var->varno == jc->group_rti)
					return true;
				jc->has_var = true;
				return false;
			}
		case T_Aggref:
		case T_GroupingFunc:
		case T_WindowFunc:
		case T_SubLink:
		case T_SubPlan:
		case T_AlternativeSubPlan:
		case T_PlaceHolderVar:
		case T_CurrentOfExpr:
		case T_SetToDefault:
		case T_NextValueExpr:
#if PG_VERSION_NUM >= 170000
		case T_MergeSupportFunc:
#endif
#if PG_VERSION_NUM >= 180000
		case T_ReturningExpr:
#endif
		case T_Query:
			return true;
		case T_Param:
			if (((Param *) node)->paramkind != PARAM_EXTERN)
				return true;
			return false;
		default:
			break;
	}
	return expression_tree_walker(node, not_joinable_walker, context);
}

static bool
is_joinable(Node *expr, RewriteContext *cxt)
{
	JoinableContext jc = {cxt->group_rti, false};

	if (not_joinable_walker(expr, &jc) || !jc.has_var)
		return false;
	if (contain_volatile_functions(expr) || expression_returns_set(expr))
		return false;
	return true;
}

/*
 * Find or add the join that follows ref_expr into class relid.  Returns
 * NULL if the class cannot be joined against.
 */
static DerefJoin *
get_deref_join(RewriteContext *cxt, Node *ref_expr, Oid relid)
{
	Query	   *query = cxt->query;
	ListCell   *lc;
	Relation	rel;
	ClassInfo  *info;
	ParseState *pstate;
	ParseNamespaceItem *nsitem;
	RangeTblEntry *joinrte;
	JoinExpr   *join;
	DerefJoin  *dj;
	Var		   *selfvar;
	OpExpr	   *cond;
	Form_pg_attribute selfatt;

	foreach(lc, cxt->joins)
	{
		dj = (DerefJoin *) lfirst(lc);
		if (dj->relid == relid && equal(dj->ref_expr, ref_expr))
			return dj;
	}

	if (query->jointree == NULL || query->jointree->fromlist == NIL)
		return NULL;

	/*
	 * The planner expects every relation in the range table to be locked
	 * already.  Row-level security is applied by the rewriter, which this
	 * relation would bypass, so leave such classes to deref(), which
	 * refuses them.
	 */
	rel = try_table_open(relid, AccessShareLock);
	if (rel == NULL)
		return NULL;			/* dropped meanwhile: deref() will say so */
	info = objects_class_info(rel);
	if (info->self_attno == 0 || !OidIsValid(info->self_index) ||
		!class_is_joinable(rel))
	{
		table_close(rel, NoLock);
		return NULL;
	}
	selfatt = TupleDescAttr(RelationGetDescr(rel), info->self_attno - 1);

	/* the class, with its subclasses */
	pstate = make_parsestate(NULL);
	pstate->p_rtable = query->rtable;
	pstate->p_rteperminfos = query->rteperminfos;
	nsitem = addRangeTableEntryForRelation(pstate, rel, AccessShareLock,
										   NULL, true, false);
	query->rtable = pstate->p_rtable;
	query->rteperminfos = pstate->p_rteperminfos;
	nsitem->p_perminfo->requiredPerms |= ACL_SELECT;
	nsitem->p_perminfo->selectedCols =
		bms_add_member(nsitem->p_perminfo->selectedCols,
					   info->self_attno - FirstLowInvalidHeapAttributeNumber);

	/* a join RTE, built the way transform_MERGE_to_join() builds one */
	joinrte = makeNode(RangeTblEntry);
	joinrte->rtekind = RTE_JOIN;
	joinrte->jointype = JOIN_LEFT;
	joinrte->joinmergedcols = 0;
	joinrte->joinaliasvars = NIL;
	joinrte->joinleftcols = NIL;
	joinrte->joinrightcols = NIL;
	joinrte->join_using_alias = NULL;
	joinrte->alias = NULL;
	joinrte->eref = makeAlias("*DEREF*", NIL);
	joinrte->lateral = false;
	joinrte->inh = false;
	joinrte->inFromCl = false;
	query->rtable = lappend(query->rtable, joinrte);

	dj = (DerefJoin *) palloc(sizeof(DerefJoin));
	dj->ref_expr = copyObject(ref_expr);
	dj->relid = relid;
	dj->rti = nsitem->p_rtindex;
	dj->joinrti = list_length(query->rtable);

	/* <everything so far> LEFT JOIN class ON class.self = ref_expr */
	selfvar = makeVar(dj->rti, info->self_attno, selfatt->atttypid,
					  selfatt->atttypmod, selfatt->attcollation, 0);
	cond = (OpExpr *) make_opclause(cxt->eq_opr, BOOLOID, false,
									(Expr *) selfvar,
									(Expr *) copyObject(ref_expr),
									InvalidOid, InvalidOid);
	cond->opfuncid = get_opcode(cxt->eq_opr);

	join = makeNode(JoinExpr);
	join->jointype = JOIN_LEFT;
	join->isNatural = false;
	if (list_length(query->jointree->fromlist) == 1)
		join->larg = (Node *) linitial(query->jointree->fromlist);
	else
		join->larg = (Node *) makeFromExpr(query->jointree->fromlist, NULL);
	join->rarg = (Node *) makeNode(RangeTblRef);
	((RangeTblRef *) join->rarg)->rtindex = dj->rti;
	join->usingClause = NIL;
	join->join_using_alias = NULL;
	join->quals = (Node *) cond;
	join->alias = NULL;
	join->rtindex = dj->joinrti;
	query->jointree->fromlist = list_make1(join);

	table_close(rel, NoLock);
	cxt->joins = lappend(cxt->joins, dj);
	return dj;
}

static Node *
deref_mutator(Node *node, void *context)
{
	RewriteContext *cxt = (RewriteContext *) context;
	Node	   *ref_expr;
	Oid			relid;

	if (node == NULL)
		return NULL;

	/* subqueries are separate scopes, handled by rewrite_walker */
	if (IsA(node, Query))
		return node;

	/* (x::cls).field */
	if (IsA(node, FieldSelect) &&
		is_deref_call((Node *) ((FieldSelect *) node)->arg, cxt, &ref_expr, &relid))
	{
		FieldSelect *fs = (FieldSelect *) node;
		Node	   *inner = deref_mutator(ref_expr, context);

		if (is_joinable(inner, cxt))
		{
			DerefJoin  *dj = get_deref_join(cxt, inner, relid);

			if (dj != NULL)
			{
				RTEPermissionInfo *perminfo =
					getRTEPermissionInfo(cxt->query->rteperminfos,
										 rt_fetch(dj->rti, cxt->query->rtable));
				Var		   *var = makeVar(dj->rti, fs->fieldnum, fs->resulttype,
										  fs->resulttypmod, fs->resultcollid, 0);

				var->varnullingrels = bms_make_singleton(dj->joinrti);
				perminfo->selectedCols =
					bms_add_member(perminfo->selectedCols,
								   fs->fieldnum - FirstLowInvalidHeapAttributeNumber);
				return (Node *) var;
			}
		}
		/* fall through: keep dereferencing, but still rewrite below */
	}
	/* x::cls as a whole row */
	else if (is_deref_call(node, cxt, &ref_expr, &relid))
	{
		Node	   *inner = deref_mutator(ref_expr, context);

		if (is_joinable(inner, cxt))
		{
			DerefJoin  *dj = get_deref_join(cxt, inner, relid);

			if (dj != NULL)
			{
				RangeTblEntry *rte = rt_fetch(dj->rti, cxt->query->rtable);
				RTEPermissionInfo *perminfo =
					getRTEPermissionInfo(cxt->query->rteperminfos, rte);
				Var		   *var = makeWholeRowVar(rte, dj->rti, 0, false);

				var->varnullingrels = bms_make_singleton(dj->joinrti);
				perminfo->selectedCols =
					bms_add_member(perminfo->selectedCols,
								   InvalidAttrNumber - FirstLowInvalidHeapAttributeNumber);
				return (Node *) var;
			}
		}
	}

	return expression_tree_mutator(node, deref_mutator, context);
}

/* Rewrite the dereferences of one query level.  Returns true if any. */
static bool
rewrite_one_query(Query *query, RewriteContext *proto)
{
	RewriteContext cxt = *proto;
#if PG_VERSION_NUM >= 180000
	ListCell   *lc;
	int			rti = 0;
#endif

	if (query->commandType != CMD_SELECT || query->setOperations != NULL ||
		query->rowMarks != NIL || query->hasTargetSRFs ||
		query->groupingSets != NIL || query->jointree == NULL ||
		query->jointree->fromlist == NIL)
		return false;
#if PG_VERSION_NUM < 180000
	/*
	 * Before version 18 a grouping column cannot be told from any other
	 * column here, and a dereference of one must stay what it is: a grouped
	 * query is left alone as a whole.
	 */
	if (query->groupClause != NIL)
		return false;
#endif

	cxt.query = query;
	cxt.joins = NIL;
	cxt.group_rti = 0;
#if PG_VERSION_NUM >= 180000
	/* from version 18 the grouping expressions live in an entry of their own */
	foreach(lc, query->rtable)
	{
		rti++;
		if (((RangeTblEntry *) lfirst(lc))->rtekind == RTE_GROUP)
			cxt.group_rti = rti;
	}
#endif

	query->targetList = (List *) deref_mutator((Node *) query->targetList, &cxt);
	query->jointree->quals = deref_mutator(query->jointree->quals, &cxt);
	query->havingQual = deref_mutator(query->havingQual, &cxt);
#if PG_VERSION_NUM >= 180000
	if (cxt.group_rti != 0)
	{
		RangeTblEntry *grte = rt_fetch(cxt.group_rti, query->rtable);

		grte->groupexprs = (List *) deref_mutator((Node *) grte->groupexprs, &cxt);
	}
#endif
	return cxt.joins != NIL;
}

typedef struct WalkContext
{
	RewriteContext *proto;
	bool		changed;
} WalkContext;

static bool
rewrite_walker(Node *node, void *context)
{
	WalkContext *wc = (WalkContext *) context;

	if (node == NULL)
		return false;
	if (IsA(node, Query))
	{
		Query	   *query = (Query *) node;

		/* inner levels first: they only see the range table as written */
		(void) query_tree_walker(query, rewrite_walker, context, 0);
		if (rewrite_one_query(query, wc->proto))
			wc->changed = true;
		return false;
	}
	return expression_tree_walker(node, rewrite_walker, context);
}

/* A cheap test that lets nearly every query skip all of the above. */
static bool
mentions_ref_walker(Node *node, void *context)
{
	Oid			reftype = *(Oid *) context;

	if (node == NULL)
		return false;
	if (IsA(node, FuncExpr))
	{
		FuncExpr   *fe = (FuncExpr *) node;

		if (fe->args != NIL && exprType((Node *) linitial(fe->args)) == reftype &&
			type_is_rowtype(fe->funcresulttype))
			return true;
	}
	if (IsA(node, Query))
		return query_tree_walker((Query *) node, mentions_ref_walker, context, 0);
	return expression_tree_walker(node, mentions_ref_walker, context);
}

/*
 * The join must not let anyone see what deref() would refuse.  deref()
 * returns whole rows to a user who may read the class named by the cast, and
 * refuses when row-level security is involved - a join through the parent
 * would apply the parent's policies only.  So: table-level SELECT on the
 * class, and no row-level security anywhere in its hierarchy.  The answer
 * depends on the role, which is why our plans are marked dependsOnRole.
 */
static bool
class_is_joinable(Relation rel)
{
	List	   *all;
	ListCell   *lc;
	bool		ok = true;

	if (pg_class_aclcheck(RelationGetRelid(rel), GetUserId(), ACL_SELECT) != ACLCHECK_OK)
		return false;
	all = objects_all_inheritors(RelationGetRelid(rel));
	foreach(lc, all)
	{
		HeapTuple	tup = SearchSysCache1(RELOID, ObjectIdGetDatum(lfirst_oid(lc)));

		if (!HeapTupleIsValid(tup))
			continue;
		if (((Form_pg_class) GETSTRUCT(tup))->relrowsecurity)
			ok = false;
		ReleaseSysCache(tup);
	}
	list_free(all);
	return ok;
}

static PlannedStmt *
plan_with_next(Query *parse, const char *query_string, int cursorOptions,
			   ParamListInfo boundParams)
{
	if (prev_planner_hook)
		return prev_planner_hook(parse, query_string, cursorOptions, boundParams);
	return standard_planner(parse, query_string, cursorOptions, boundParams);
}

static PlannedStmt *
objects_planner(Query *parse, const char *query_string, int cursorOptions,
				ParamListInfo boundParams)
{
	Oid			reftype;
	Query	   *joined;
	RewriteContext proto;
	WalkContext wc;
	PlannedStmt *plain_plan;
	PlannedStmt *join_plan;

	if (deref_join_mode == DEREF_JOIN_OFF ||
		!OidIsValid(reftype = objects_ref_type_oid()) ||
		!query_tree_walker(parse, mentions_ref_walker, &reftype, 0))
		return plan_with_next(parse, query_string, cursorOptions, boundParams);

	memset(&proto, 0, sizeof(proto));
	proto.reftype = reftype;
	proto.deref_func = objects_deref_func_oid();
	proto.eq_opr = OpernameGetOprid(list_make2(makeString(OBJECTS_SCHEMA),
											   makeString("=")),
									reftype, reftype);
	if (!OidIsValid(proto.eq_opr))
		return plan_with_next(parse, query_string, cursorOptions, boundParams);

	joined = copyObject(parse);
	wc.proto = &proto;
	wc.changed = false;
	(void) rewrite_walker((Node *) joined, &wc);
	if (!wc.changed)
	{
		plain_plan = plan_with_next(parse, query_string, cursorOptions, boundParams);
		plain_plan->dependsOnRole = true;
		return plain_plan;
	}

	if (deref_join_mode == DEREF_JOIN_ON)
	{
		join_plan = plan_with_next(joined, query_string, cursorOptions, boundParams);
		join_plan->dependsOnRole = true;
		return join_plan;
	}

	plain_plan = plan_with_next(parse, query_string, cursorOptions, boundParams);
	join_plan = plan_with_next(joined, query_string, cursorOptions, boundParams);
	plain_plan->dependsOnRole = true;
	join_plan->dependsOnRole = true;
	return (join_plan->planTree->total_cost < plain_plan->planTree->total_cost) ?
		join_plan : plain_plan;
}

void
objects_rewrite_init(void)
{
	DefineCustomEnumVariable("pg_objects.deref_join",
							 "Plans dereferences as joins against the class.",
							 "\"auto\" plans the query both ways and keeps the cheaper plan, "
							 "\"on\" always joins where possible, \"off\" always dereferences.",
							 &deref_join_mode,
							 DEREF_JOIN_AUTO,
							 deref_join_options,
							 PGC_USERSET,
							 0,
							 NULL, NULL, NULL);
	MarkGUCPrefixReserved("pg_objects");

	prev_planner_hook = planner_hook;
	planner_hook = objects_planner;
}
