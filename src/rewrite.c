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
#include "catalog/pg_language.h"
#include "catalog/pg_operator.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_type.h"
#include "nodes/makefuncs.h"
#include "nodes/nodeFuncs.h"
#include "nodes/plannodes.h"
#include "optimizer/optimizer.h"
#include "optimizer/planner.h"
#include "parser/parse_node.h"
#include "parser/parse_oper.h"
#include "parser/parse_relation.h"
#include "parser/parsetree.h"
#include "utils/builtins.h"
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
	List	   *funcs;			/* functions whose calls became joins */
} RewriteContext;

/*
 * Is this the function adopt() makes for the class's cast, word for word?
 * Only that one is known to do what the join does; a cast somebody defined
 * by hand, or one whose function still names a renamed class, is called.  So
 * is one that has been made to run as its owner, or with settings of its own.
 */
static bool
is_class_cast_function(Oid funcid, Oid relid)
{
	HeapTuple	tup;
	Datum		prosrc;
	bool		isnull;
	bool		result = false;

	tup = SearchSysCache1(PROCOID, ObjectIdGetDatum(funcid));
	if (!HeapTupleIsValid(tup))
		return false;
	prosrc = SysCacheGetAttr(PROCOID, tup, Anum_pg_proc_prosrc, &isnull);
	if (!isnull && ((Form_pg_proc) GETSTRUCT(tup))->prolang == SQLlanguageId &&
		!((Form_pg_proc) GETSTRUCT(tup))->prosecdef &&
		heap_attisnull(tup, Anum_pg_proc_proconfig, NULL))
	{
		char	   *rel = get_rel_name(relid);
		char	   *nsp = get_namespace_name(get_rel_namespace(relid));

		if (rel != NULL && nsp != NULL)
		{
			char	   *body = psprintf("SELECT " OBJECTS_SCHEMA ".deref($1, NULL::%s)",
										quote_qualified_identifier(nsp, rel));

			result = (strcmp(TextDatumGetCString(prosrc), body) == 0);
		}
	}
	ReleaseSysCache(tup);
	return result;
}

static bool
may_execute(Oid funcid)
{
	return object_aclcheck(ProcedureRelationId, funcid, GetUserId(),
						   ACL_EXECUTE) == ACLCHECK_OK;
}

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
		/* an expression there would have to be evaluated: it may fail */
		if (list_length(fe->args) != 2 || !IsA(lsecond(fe->args), Const))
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
	if (fe->funcid != cxt->deref_func && !is_class_cast_function(fe->funcid, typrelid))
		return false;
	/* a join calls no function: who may not call it is told so, not served */
	if (!may_execute(fe->funcid) || !may_execute(cxt->deref_func))
		return false;
	*ref_expr = (Node *) linitial(fe->args);
	*relid = typrelid;
	return true;
}

/*
 * May the reference expression be evaluated as a join condition?
 *
 * There it is evaluated for every row of this query level, also for those
 * that a CASE, a FILTER or a WHERE clause kept away from it.  So it must be a
 * function of this level's rows that cannot fail: columns, and what merely
 * selects among them.  Of functions and operators, those marked leakproof
 * qualify, which by definition raise no error that depends on their
 * arguments.  Everything not listed is refused.
 *
 * A column is not always just that: of a subquery (or view, or CTE) it stands
 * for an expression, and the planner may put that in its place; the same goes
 * for a virtual generated column.  So columns are followed to where they are
 * stored.
 */
typedef struct JoinableContext
{
	Query	   *query;			/* the level the expression belongs to */
	int			group_rti;
	bool		has_var;
} JoinableContext;

static bool not_joinable_walker(Node *node, void *context);

static int
group_rte_index(Query *query)
{
#if PG_VERSION_NUM >= 180000
	/* from version 18 the grouping expressions live in an entry of their own */
	ListCell   *lc;

	foreach(lc, query->rtable)
		if (((RangeTblEntry *) lfirst(lc))->rtekind == RTE_GROUP)
			return foreach_current_index(lc) + 1;
#endif
	return 0;
}

static bool
is_virtual_column(Oid relid, AttrNumber attno)
{
#if PG_VERSION_NUM >= 180000
	if (attno > 0)
		return get_attgenerated(relid, attno) == ATTRIBUTE_GENERATED_VIRTUAL;
	if (attno == 0)
	{
		/* the whole row; the planner has the table locked, or soon will */
		Relation	rel = try_table_open(relid, AccessShareLock);
		bool		result;

		if (rel == NULL)
			return true;
		result = RelationGetDescr(rel)->constr != NULL &&
			RelationGetDescr(rel)->constr->has_generated_virtual;
		table_close(rel, NoLock);
		return result;
	}
#endif
	return false;
}

/* May evaluating output column attno of the subquery fail? */
static bool
subquery_column_may_fail(Query *subquery, AttrNumber attno)
{
	JoinableContext jc = {subquery, 0, false};
	TargetEntry *tle;
	ListCell   *lc;

	check_stack_depth();
	/* the whole row, or something that writes */
	if (attno <= 0 || subquery->commandType != CMD_SELECT)
		return true;
	tle = get_tle_by_resno(subquery->targetList, attno);
	if (tle == NULL)
		return true;
	if (subquery->setOperations == NULL)
		return not_joinable_walker((Node *) tle->expr, &jc);

	/* UNION and the like: the same column of each of the queries combined */
	if (!IsA(tle->expr, Var))
		return true;
	foreach(lc, subquery->rtable)
	{
		RangeTblEntry *rte = (RangeTblEntry *) lfirst(lc);

		if (rte->rtekind != RTE_SUBQUERY ||
			subquery_column_may_fail(rte->subquery, attno))
			return true;
	}
	return false;
}

/* May the column be anything but a value that is stored somewhere? */
static bool
column_may_fail(Var *var, JoinableContext *jc)
{
	RangeTblEntry *rte = rt_fetch(var->varno, jc->query->rtable);
	ListCell   *lc;

	switch (rte->rtekind)
	{
		case RTE_RELATION:
			return is_virtual_column(rte->relid, var->varattno);
		case RTE_NAMEDTUPLESTORE:
			return false;
		case RTE_JOIN:
			if (var->varattno <= 0 || var->varattno > list_length(rte->joinaliasvars))
				return true;
			return not_joinable_walker((Node *) list_nth(rte->joinaliasvars, var->varattno - 1), jc);
		case RTE_SUBQUERY:
			return subquery_column_may_fail(rte->subquery, var->varattno);
		case RTE_CTE:
			if (rte->ctelevelsup != 0 || rte->self_reference)
				return true;
			foreach(lc, jc->query->cteList)
			{
				CommonTableExpr *cte = (CommonTableExpr *) lfirst(lc);

				if (strcmp(cte->ctename, rte->ctename) == 0)
					return cte->cterecursive ||
						subquery_column_may_fail((Query *) cte->ctequery, var->varattno);
			}
			return true;
#if PG_VERSION_NUM >= 180000
		case RTE_GROUP:
			/* reached in subqueries only */
			if (var->varattno <= 0 || var->varattno > list_length(rte->groupexprs))
				return true;
			return not_joinable_walker((Node *) list_nth(rte->groupexprs, var->varattno - 1), jc);
#endif
		default:
			return true;
	}
}

static bool
may_fail(Oid funcid, void *context)
{
	return !get_func_leakproof(funcid);
}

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

				if (var->varlevelsup != 0 || var->varno == jc->group_rti ||
					column_may_fail(var, jc))
					return true;
				jc->has_var = true;
				return false;
			}
		case T_Param:
			return ((Param *) node)->paramkind != PARAM_EXTERN;
		case T_List:
		case T_Const:
		case T_FieldSelect:
		case T_RelabelType:
		case T_CollateExpr:
		case T_CoalesceExpr:
		case T_CaseExpr:
		case T_CaseWhen:
		case T_CaseTestExpr:
		case T_BoolExpr:
		case T_NullTest:
		case T_BooleanTest:
			break;
		case T_FuncExpr:
		case T_OpExpr:
		case T_DistinctExpr:
		case T_NullIfExpr:
		case T_ScalarArrayOpExpr:
			if (check_functions_in_node(node, may_fail, NULL))
				return true;
			break;
		default:
			return true;
	}
	return expression_tree_walker(node, not_joinable_walker, context);
}

static bool
is_joinable(Node *expr, RewriteContext *cxt)
{
	JoinableContext jc = {cxt->query, cxt->group_rti, false};

	if (not_joinable_walker(expr, &jc) || !jc.has_var)
		return false;
	if (contain_volatile_functions(expr) || expression_returns_set(expr))
		return false;
	return true;
}

/*
 * Does the class still have the attribute as the query knows it?  A query
 * that dereferences a class need not name it in its range table, so a cached
 * one is not analyzed again when the class is altered: it may be planned
 * with the type an attribute had before ALTER COLUMN TYPE, or with one that
 * has been dropped.  deref() leads to the executor's own check for that; a
 * Var made from the stale type would have the stored bytes misread.
 */
static bool
field_is_current(Relation rel, FieldSelect *fs)
{
	TupleDesc	desc = RelationGetDescr(rel);
	Form_pg_attribute att;

	if (fs->fieldnum <= 0 || fs->fieldnum > desc->natts)
		return false;
	att = TupleDescAttr(desc, fs->fieldnum - 1);
	return !att->attisdropped && att->atttypid == fs->resulttype &&
		att->atttypmod == fs->resulttypmod && att->attcollation == fs->resultcollid;
}

/*
 * Find or add the join that follows ref_expr into class relid, to read the
 * attribute that fs selects, or the whole row if fs is NULL.  Returns NULL if
 * the class cannot be joined against.
 */
static DerefJoin *
get_deref_join(RewriteContext *cxt, Node *ref_expr, Oid relid, FieldSelect *fs)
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
		{
			bool		current = true;

			if (fs != NULL)
			{
				rel = table_open(relid, NoLock);	/* locked below, earlier */
				current = field_is_current(rel, fs);
				table_close(rel, NoLock);
			}
			return current ? dj : NULL;
		}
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
		!class_is_joinable(rel) || (fs != NULL && !field_is_current(rel, fs)))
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

/*
 * The same call with another reference argument.  The query is our own copy,
 * so what does not change can be shared.
 */
static Node *
with_ref_argument(FuncExpr *call, Node *ref_expr)
{
	FuncExpr   *result = makeNode(FuncExpr);

	memcpy(result, call, sizeof(FuncExpr));
	result->args = list_copy(call->args);
	linitial(result->args) = ref_expr;
	return (Node *) result;
}

/* An attribute (fs), or the whole row (fs NULL), of the joined class. */
static Node *
joined_class_var(RewriteContext *cxt, DerefJoin *dj, FieldSelect *fs, FuncExpr *call)
{
	RangeTblEntry *rte = rt_fetch(dj->rti, cxt->query->rtable);
	RTEPermissionInfo *perminfo = getRTEPermissionInfo(cxt->query->rteperminfos, rte);
	AttrNumber	attno = (fs != NULL) ? fs->fieldnum : InvalidAttrNumber;
	Var		   *var;

	if (fs != NULL)
		var = makeVar(dj->rti, attno, fs->resulttype, fs->resulttypmod,
					  fs->resultcollid, 0);
	else
		var = makeWholeRowVar(rte, dj->rti, 0, false);
	var->varnullingrels = bms_make_singleton(dj->joinrti);
	perminfo->selectedCols = bms_add_member(perminfo->selectedCols,
											attno - FirstLowInvalidHeapAttributeNumber);
	cxt->funcs = list_append_unique_oid(cxt->funcs, call->funcid);
	cxt->funcs = list_append_unique_oid(cxt->funcs, cxt->deref_func);
	return (Node *) var;
}

static Node *
deref_mutator(Node *node, void *context)
{
	RewriteContext *cxt = (RewriteContext *) context;
	FieldSelect *fs = NULL;
	Node	   *call = node;
	Node	   *ref_expr;
	Oid			relid;

	check_stack_depth();
	CHECK_FOR_INTERRUPTS();

	if (node == NULL)
		return NULL;

	/* subqueries are separate scopes, handled by rewrite_walker */
	if (IsA(node, Query))
		return node;

	/* (x::cls).field, or x::cls as a whole row */
	if (IsA(node, FieldSelect))
	{
		fs = (FieldSelect *) node;
		call = (Node *) fs->arg;
	}
	if (is_deref_call(call, cxt, &ref_expr, &relid))
	{
		Node	   *inner = deref_mutator(ref_expr, context);

		if (is_joinable(inner, cxt))
		{
			DerefJoin  *dj = get_deref_join(cxt, inner, relid, fs);

			if (dj != NULL)
				return joined_class_var(cxt, dj, fs, (FuncExpr *) call);
		}

		/*
		 * Keep dereferencing, with the argument as rewritten: going over it
		 * again here would double the work at each step of a path.
		 */
		call = with_ref_argument((FuncExpr *) call, inner);
		if (fs != NULL)
		{
			FieldSelect *newfs = makeNode(FieldSelect);

			memcpy(newfs, fs, sizeof(FieldSelect));
			newfs->arg = (Expr *) call;
			return (Node *) newfs;
		}
		return call;
	}

	return expression_tree_mutator(node, deref_mutator, context);
}

/*
 * May the rows of this query come in an order that its author can count on,
 * by the way PostgreSQL works if not by the SQL standard?  From a sorted
 * subquery they do (the documentation recommends one to feed ordered input
 * to an aggregate), and from a function or a list of values.
 */
static bool
has_ordered_input(Query *query)
{
	ListCell   *lc;

	check_stack_depth();
	foreach(lc, query->rtable)
	{
		RangeTblEntry *rte = (RangeTblEntry *) lfirst(lc);
		Query	   *subquery = NULL;

		switch (rte->rtekind)
		{
			case RTE_FUNCTION:
			case RTE_TABLEFUNC:
			case RTE_VALUES:
				return true;
			case RTE_SUBQUERY:
				subquery = rte->subquery;
				break;
			case RTE_CTE:
				{
					ListCell   *lc2;

					/* a recursive query promises no order; one of an outer level may */
					if (rte->self_reference)
						break;
					if (rte->ctelevelsup > 0)
						return true;
					foreach(lc2, query->cteList)
					{
						CommonTableExpr *cte = (CommonTableExpr *) lfirst(lc2);

						if (strcmp(cte->ctename, rte->ctename) == 0 && !cte->cterecursive)
							subquery = (Query *) cte->ctequery;
					}
					break;
				}
			default:
				break;
		}
		if (subquery != NULL && IsA(subquery, Query) &&
			(subquery->sortClause != NIL || has_ordered_input(subquery)))
			return true;
	}
	return false;
}

/* Rewrite the dereferences of one query level.  Returns true if any. */
static bool
rewrite_one_query(Query *query, RewriteContext *proto)
{
	RewriteContext cxt = *proto;

	if (query->commandType != CMD_SELECT || query->setOperations != NULL ||
		query->rowMarks != NIL || query->hasTargetSRFs ||
		query->groupingSets != NIL || query->jointree == NULL ||
		query->jointree->fromlist == NIL)
		return false;

	/*
	 * A join need not keep the order of its input.  That matters unless this
	 * level puts its own result in order and computes nothing before that.
	 */
	if ((query->sortClause == NIL || query->hasAggs || query->hasWindowFuncs ||
		 query->distinctClause != NIL) &&
		has_ordered_input(query))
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
	cxt.group_rti = group_rte_index(query);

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
	proto->funcs = list_concat_unique_oid(proto->funcs, cxt.funcs);
	return cxt.joins != NIL;
}

typedef struct WalkContext
{
	RewriteContext *proto;
	bool		changed;
	bool		locking;		/* an enclosing level locks rows we refer to */
} WalkContext;

/* Does the query refer to a level outside itself? */
static bool
refers_outward_walker(Node *node, void *context)
{
	int			depth = *(int *) context;

	if (node == NULL)
		return false;
	if (IsA(node, Var))
		return (int) ((Var *) node)->varlevelsup > depth;
	if (IsA(node, Aggref) && (int) ((Aggref *) node)->agglevelsup > depth)
		return true;
	if (IsA(node, GroupingFunc) && (int) ((GroupingFunc *) node)->agglevelsup > depth)
		return true;
	if (IsA(node, Query))
	{
		int			inner = depth + 1;

		return query_tree_walker((Query *) node, refers_outward_walker, &inner, 0);
	}
	return expression_tree_walker(node, refers_outward_walker, context);
}

static bool
refers_outward(Query *query)
{
	int			depth = 0;

	return query_tree_walker(query, refers_outward_walker, &depth, 0);
}

static bool
rewrite_walker(Node *node, void *context)
{
	WalkContext *wc = (WalkContext *) context;

	if (node == NULL)
		return false;
	if (IsA(node, Query))
	{
		Query	   *query = (Query *) node;
		bool		outer_locking = wc->locking;
		bool		follows_locked;

		/*
		 * UPDATE, DELETE, MERGE and SELECT FOR UPDATE look at a row again if
		 * it was changed while they waited for its lock.  A dereference then
		 * follows the reference the row holds now, whereas a joined class
		 * contributes the object it found before.  (The level itself is left
		 * alone for that reason, too.)  A subquery is concerned if it uses
		 * columns from outside.
		 */
		follows_locked = outer_locking && refers_outward(query);
		wc->locking = follows_locked || query->rowMarks != NIL ||
			query->commandType == CMD_UPDATE || query->commandType == CMD_DELETE ||
			query->commandType == CMD_MERGE;

		/* inner levels first: they only see the range table as written */
		(void) query_tree_walker(query, rewrite_walker, context, 0);
		wc->locking = outer_locking;
		if (!follows_locked && rewrite_one_query(query, wc->proto))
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
 * Tell deref() which attribute of the object is wanted, where the class has
 * virtual generated columns.  It then computes that one, if it is one of
 * them, and none that nobody asked for, whose expression may fail: as with a
 * query on the class.  The type modifier of the NULL that names the class
 * carries the number; it has no other use there.  (Plans dereferences made
 * through the class's cast as the call of deref() that is the cast function's
 * body, which the planner would do as well.)
 */
#if PG_VERSION_NUM >= 180000
static Node *
narrow_mutator(Node *node, void *context)
{
	RewriteContext *cxt = (RewriteContext *) context;

	check_stack_depth();
	if (node == NULL)
		return NULL;
	if (IsA(node, Query))
		return (Node *) query_tree_mutator((Query *) node, narrow_mutator, context, 0);
	if (IsA(node, FieldSelect))
	{
		FieldSelect *fs = (FieldSelect *) node;
		Node	   *ref_expr;
		Oid			relid;

		if (fs->fieldnum > 0 &&
			is_deref_call((Node *) fs->arg, cxt, &ref_expr, &relid) &&
			is_virtual_column(relid, 0))
		{
			FuncExpr   *old = (FuncExpr *) fs->arg;
			FieldSelect *newfs = makeNode(FieldSelect);
			Const	   *model;
			FuncExpr   *call;

			/* without looking up the type, which may just have been dropped */
			model = makeConst(old->funcresulttype, fs->fieldnum, InvalidOid,
							  -1, (Datum) 0, true, false);

			call = makeFuncExpr(cxt->deref_func, old->funcresulttype,
								list_make2(narrow_mutator(ref_expr, context), model),
								InvalidOid, InvalidOid, old->funcformat);
			call->location = old->location;
			memcpy(newfs, fs, sizeof(FieldSelect));
			newfs->arg = (Expr *) call;
			cxt->funcs = list_append_unique_oid(cxt->funcs, old->funcid);
			return (Node *) newfs;
		}
	}
	return expression_tree_mutator(node, narrow_mutator, context);
}
#endif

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

/* PostgreSQL 19 hands the EXPLAIN state, if any, to the planner */
#if PG_VERSION_NUM >= 190000
#define EXPLAIN_PARAM	, ExplainState *es
#define EXPLAIN_ARG		, es
#else
#define EXPLAIN_PARAM
#define EXPLAIN_ARG
#endif

static PlannedStmt *
plan_with_next(Query *parse, const char *query_string, int cursorOptions,
			   ParamListInfo boundParams EXPLAIN_PARAM)
{
	if (prev_planner_hook)
		return prev_planner_hook(parse, query_string, cursorOptions, boundParams EXPLAIN_ARG);
	return standard_planner(parse, query_string, cursorOptions, boundParams EXPLAIN_ARG);
}

/* Note what a plan of ours depends on besides what is in it. */
static PlannedStmt *
finish_plan(PlannedStmt *plan, List *funcs)
{
	ListCell   *lc;

	/* what we do depends on what the user may read and call */
	plan->dependsOnRole = true;

	/*
	 * The functions that were replaced do not appear in the plan, but it is
	 * void when one of them is changed or its privileges are.
	 */
	foreach(lc, funcs)
	{
		PlanInvalItem *item = makeNode(PlanInvalItem);

		item->cacheId = PROCOID;
		item->hashValue = GetSysCacheHashValue1(PROCOID, ObjectIdGetDatum(lfirst_oid(lc)));
		plan->invalItems = lappend(plan->invalItems, item);
	}
	return plan;
}

static bool
is_cheaper(const PlannedStmt *a, const PlannedStmt *b)
{
#if PG_VERSION_NUM >= 180000
	/* since version 18 the enable_* settings do not show in the cost */
	if (a->planTree->disabled_nodes != b->planTree->disabled_nodes)
		return a->planTree->disabled_nodes < b->planTree->disabled_nodes;
#endif
	return a->planTree->total_cost < b->planTree->total_cost;
}

static PlannedStmt *
objects_planner(Query *parse, const char *query_string, int cursorOptions,
				ParamListInfo boundParams EXPLAIN_PARAM)
{
	Oid			reftype;
	Query	   *joined;
	RewriteContext proto;
	WalkContext wc;
	PlannedStmt *plain_plan;
	PlannedStmt *join_plan;

	if (!OidIsValid(reftype = objects_ref_type_oid()) ||
		!query_tree_walker(parse, mentions_ref_walker, &reftype, 0))
		return plan_with_next(parse, query_string, cursorOptions, boundParams EXPLAIN_ARG);

	memset(&proto, 0, sizeof(proto));
	proto.reftype = reftype;
	proto.deref_func = objects_deref_func_oid();
	proto.eq_opr = OpernameGetOprid(list_make2(makeString(OBJECTS_SCHEMA),
											   makeString("=")),
									reftype, reftype);
	if (!OidIsValid(proto.eq_opr))
		return plan_with_next(parse, query_string, cursorOptions, boundParams EXPLAIN_ARG);

#if PG_VERSION_NUM >= 180000
	parse = query_tree_mutator(parse, narrow_mutator, &proto, 0);
#endif

	/*
	 * No joins in a cursor's query: UPDATE ... WHERE CURRENT OF finds its row
	 * in a plan that scans the table, not in one that joins it.  (Cursors are
	 * planned for a fast start, which suits dereferencing anyway.)
	 */
	if (deref_join_mode == DEREF_JOIN_OFF ||
		(cursorOptions & CURSOR_OPT_FAST_PLAN) != 0)
	{
		plain_plan = plan_with_next(parse, query_string, cursorOptions, boundParams EXPLAIN_ARG);
		return finish_plan(plain_plan, proto.funcs);
	}

	joined = copyObject(parse);
	wc.proto = &proto;
	wc.changed = false;
	wc.locking = false;
	(void) rewrite_walker((Node *) joined, &wc);
	if (!wc.changed)
	{
		plain_plan = plan_with_next(parse, query_string, cursorOptions, boundParams EXPLAIN_ARG);
		return finish_plan(plain_plan, proto.funcs);
	}

	if (deref_join_mode == DEREF_JOIN_ON)
	{
		join_plan = plan_with_next(joined, query_string, cursorOptions, boundParams EXPLAIN_ARG);
		return finish_plan(join_plan, proto.funcs);
	}

	plain_plan = plan_with_next(parse, query_string, cursorOptions, boundParams EXPLAIN_ARG);
	join_plan = plan_with_next(joined, query_string, cursorOptions, boundParams EXPLAIN_ARG);
	if (is_cheaper(join_plan, plain_plan))
		return finish_plan(join_plan, proto.funcs);
	return finish_plan(plain_plan, proto.funcs);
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
