/*
 * util.c
 *
 * Small catalog helpers for the SQL-level API.
 */
#include "pg_objects.h"

#include "access/htup_details.h"
#include "access/relation.h"
#include "access/table.h"
#include "access/xact.h"
#include "access/tableam.h"
#include "catalog/dependency.h"
#include "catalog/namespace.h"
#include "catalog/objectaccess.h"
#include "access/genam.h"
#include "catalog/indexing.h"
#include "catalog/pg_cast.h"
#include "catalog/pg_depend.h"
#include "utils/fmgroids.h"
#include "catalog/pg_inherits.h"
#include "storage/lmgr.h"
#include "storage/lockdefs.h"
#include "catalog/pg_class.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_type.h"
#include "commands/trigger.h"
#include "executor/tuptable.h"
#include "miscadmin.h"
#include "nodes/parsenodes.h"
#include "optimizer/optimizer.h"
#include "tcop/deparse_utility.h"
#include "utils/acl.h"
#include "utils/array.h"
#include "utils/fmgrprotos.h"
#include "utils/inval.h"
#include "utils/lsyscache.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"

/*
 * Does the object already have an automatic dependency on the table?  (Seen
 * with the catalog snapshot: one recorded earlier in this command is not.)
 */
static bool
depends_on_table(Oid classid, Oid objid, Oid relid)
{
	Relation	deprel = table_open(DependRelationId, AccessShareLock);
	ScanKeyData key[2];
	SysScanDesc scan;
	HeapTuple	tup;
	bool		found = false;

	ScanKeyInit(&key[0], Anum_pg_depend_classid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(classid));
	ScanKeyInit(&key[1], Anum_pg_depend_objid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(objid));
	scan = systable_beginscan(deprel, DependDependerIndexId, true, NULL, 2, key);
	while (HeapTupleIsValid(tup = systable_getnext(scan)))
	{
		Form_pg_depend dep = (Form_pg_depend) GETSTRUCT(tup);

		if (dep->refclassid == RelationRelationId && dep->refobjid == relid &&
			dep->refobjsubid == 0 && dep->deptype == DEPENDENCY_AUTO)
		{
			found = true;
			break;
		}
	}
	systable_endscan(scan);
	table_close(deprel, AccessShareLock);
	return found;
}

PG_FUNCTION_INFO_V1(objects_bind_to_class);

/*
 * bind_to_class(func regprocedure, tbl regclass)
 *
 * The per-class dereferencing function and cast necessarily depend on the
 * table's row type, which would normally force DROP TABLE ... CASCADE.  Add
 * an automatic dependency on the table so that they simply go away with it.
 */
Datum
objects_bind_to_class(PG_FUNCTION_ARGS)
{
	Oid			funcoid = PG_GETARG_OID(0);
	Oid			relid = PG_GETARG_OID(1);
	Oid			rowtype = get_rel_type_id(relid);
	Oid			reftype = objects_ref_type_oid();
	Oid			castoid;
	ObjectAddress table;
	ObjectAddress dependent;

	if (!object_ownercheck(RelationRelationId, relid, GetUserId()))
		aclcheck_error(ACLCHECK_NOT_OWNER, OBJECT_TABLE, get_rel_name(relid));
	if (!object_ownercheck(ProcedureRelationId, funcoid, GetUserId()))
		aclcheck_error(ACLCHECK_NOT_OWNER, OBJECT_FUNCTION, get_func_name(funcoid));
	if (get_func_rettype(funcoid) != rowtype)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("function does not return the row type of the table")));

	ObjectAddressSet(table, RelationRelationId, relid);
	ObjectAddressSet(dependent, ProcedureRelationId, funcoid);
	if (!depends_on_table(ProcedureRelationId, funcoid, relid))
		recordDependencyOn(&dependent, &table, DEPENDENCY_AUTO);

	castoid = GetSysCacheOid2(CASTSOURCETARGET, Anum_pg_cast_oid,
							  ObjectIdGetDatum(reftype),
							  ObjectIdGetDatum(rowtype));
	if (OidIsValid(castoid))
	{
		/* once only: a repair of the function's dependency gets here again */
		ObjectAddressSet(dependent, CastRelationId, castoid);
		if (!depends_on_table(CastRelationId, castoid, relid))
			recordDependencyOn(&dependent, &table, DEPENDENCY_AUTO);
	}
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(objects_identity_default_ok);

/*
 * identity_default_ok(tbl regclass)
 *
 * Does the table's identity column have a default that mints identities of
 * this very table, i.e. make_ref(tbl, <something volatile such as nextval()>)?
 * A default inherited from the parent names the parent and fails this test.
 */
Datum
objects_identity_default_ok(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OID(0);
	Relation	rel = objects_table_open(relid, AccessShareLock);
	ClassInfo  *info = objects_class_info(rel);
	TupleConstr *constr = RelationGetDescr(rel)->constr;
	bool		ok = false;

	if (info->self_attno != 0 && constr != NULL)
	{
		for (int i = 0; i < constr->num_defval; i++)
		{
			Node	   *expr;
			char	   *fname;

			if (constr->defval[i].adnum != info->self_attno)
				continue;
			expr = stringToNode(constr->defval[i].adbin);
			fname = IsA(expr, FuncExpr) ? get_func_name(((FuncExpr *) expr)->funcid) : NULL;
			if (fname != NULL && list_length(((FuncExpr *) expr)->args) == 2 &&
				strcmp(fname, "make_ref") == 0 &&
				get_func_namespace(((FuncExpr *) expr)->funcid) == get_namespace_oid(OBJECTS_SCHEMA, true))
			{
				Node	   *a1 = (Node *) linitial(((FuncExpr *) expr)->args);
				Node	   *a2 = (Node *) lsecond(((FuncExpr *) expr)->args);

				ok = IsA(a1, Const) && !((Const *) a1)->constisnull &&
					DatumGetObjectId(((Const *) a1)->constvalue) == relid &&
					contain_volatile_functions(a2);
			}
			break;
		}
	}
	table_close(rel, AccessShareLock);
	PG_RETURN_BOOL(ok);
}

/*
 * lock_hierarchy(tbl regclass)
 *
 * Lock a class and all its subclasses the way ALTER TABLE ... ADD FOREIGN KEY
 * locks the referenced table: no concurrent writes, no new subclasses, until
 * the caller's transaction ends.  Like a foreign key, this takes the
 * REFERENCES privilege rather than the privileges LOCK TABLE asks for.
 */
PG_FUNCTION_INFO_V1(objects_lock_hierarchy);
Datum
objects_lock_hierarchy(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OID(0);
	bool		missing = false;
	AclResult	aclresult = pg_class_aclcheck_ext(relid, GetUserId(), ACL_REFERENCES, &missing);
	char	   *name = missing ? NULL : get_rel_name(relid);

	/* not locked yet: it may go at any moment */
	if (name == NULL)
		ereport(ERROR,
				(errcode(ERRCODE_UNDEFINED_TABLE),
				 errmsg("relation with OID %u does not exist", relid)));
	if (aclresult != ACLCHECK_OK)
		aclcheck_error(aclresult, OBJECT_TABLE, name);
	/* find_all_inheritors() locks the children only */
	LockRelationOid(relid, ShareRowExclusiveLock);
	/* it may have been dropped, or the privilege revoked, while we waited */
	aclresult = pg_class_aclcheck_ext(relid, GetUserId(), ACL_REFERENCES, &missing);
	if (missing || !SearchSysCacheExists1(RELOID, ObjectIdGetDatum(relid)))
		ereport(ERROR,
				(errcode(ERRCODE_UNDEFINED_TABLE),
				 errmsg("relation with OID %u does not exist", relid)));
	if (aclresult != ACLCHECK_OK)
		aclcheck_error(aclresult, OBJECT_TABLE, name);
	(void) find_all_inheritors(relid, ShareRowExclusiveLock, NULL);
	PG_RETURN_VOID();
}

/*
 * lock_table(tbl regclass, exclusive boolean, recurse boolean,
 *            missing_ok boolean) RETURNS boolean
 *
 * Lock a table by its OID until the end of the transaction.  The SQL-level
 * API builds its commands from table names; a regclass value is turned back
 * into a name each time, so a table that another session renames, moves to
 * another schema or drops in between would be missed or, worse, mistaken
 * for a table that has taken its name.  Any lock on the table keeps its
 * existence, its name and its schema membership fixed (not the name of the
 * schema itself), so the API takes the lock its commands need first.
 *
 * exclusive: ACCESS EXCLUSIVE, for the owner only; otherwise SHARE ROW
 * EXCLUSIVE (what CREATE TRIGGER takes), for the owner and for roles that
 * could take that lock with LOCK TABLE or CREATE TRIGGER.  recurse: lock
 * the tables below it as well; as with LOCK TABLE, the privilege is checked
 * on the named table only.  Returns false, with missing_ok, if the table
 * does not exist (any more).
 */
typedef struct LockTarget
{
	bool		exists;
	char		relkind;
	Oid			owner;
	char		name[NAMEDATALEN];
} LockTarget;

static void
lock_target_read(Oid relid, LockTarget *target)
{
	HeapTuple	tup = SearchSysCache1(RELOID, ObjectIdGetDatum(relid));

	target->exists = HeapTupleIsValid(tup);
	if (target->exists)
	{
		Form_pg_class form = (Form_pg_class) GETSTRUCT(tup);

		target->relkind = form->relkind;
		target->owner = form->relowner;
		strlcpy(target->name, NameStr(form->relname), NAMEDATALEN);
		ReleaseSysCache(tup);
	}
}

PG_FUNCTION_INFO_V1(objects_lock_table);
Datum
objects_lock_table(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OID(0);
	bool		exclusive = PG_GETARG_BOOL(1);
	bool		recurse = PG_GETARG_BOOL(2);
	bool		missing_ok = PG_GETARG_BOOL(3);
	LOCKMODE	lockmode = exclusive ? AccessExclusiveLock : ShareRowExclusiveLock;
	Oid			userid = GetUserId();
	LockTarget	target;
	List	   *locked;

	lock_target_read(relid, &target);
	if (!target.exists)
	{
		if (missing_ok)
			PG_RETURN_BOOL(false);
		ereport(ERROR,
				(errcode(ERRCODE_UNDEFINED_TABLE),
				 errmsg("relation with OID %u does not exist", relid)));
	}
	/* tables only: locking, say, a sequence would block nextval() */
	if (target.relkind != RELKIND_RELATION &&
		target.relkind != RELKIND_PARTITIONED_TABLE &&
		target.relkind != RELKIND_FOREIGN_TABLE)
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("\"%s\" is not a table", target.name)));
	if (!has_privs_of_role(userid, target.owner))
	{
		static const AclMode enough[] = {ACL_UPDATE, ACL_DELETE, ACL_TRUNCATE,
#if PG_VERSION_NUM >= 170000
			ACL_MAINTAIN,
#endif
		ACL_TRIGGER};
		bool		allowed = false;

		if (exclusive)
			aclcheck_error(ACLCHECK_NOT_OWNER, OBJECT_TABLE, target.name);
		for (size_t i = 0; i < lengthof(enough) && !allowed; i++)
		{
			bool		is_missing = false;

			/* if it is missing by now, the test after the lock says so */
			allowed = pg_class_aclcheck_ext(relid, userid, enough[i],
											&is_missing) == ACLCHECK_OK || is_missing;
		}
		if (!allowed)
			aclcheck_error(ACLCHECK_NO_PRIV, OBJECT_TABLE, target.name);
	}
	LockRelationOid(relid, lockmode);
	{
		/* it may have been dropped, or have changed hands, while we waited */
		char		name[NAMEDATALEN];

		strlcpy(name, target.name, NAMEDATALEN);
		lock_target_read(relid, &target);
		if (!target.exists)
		{
			UnlockRelationOid(relid, lockmode);
			if (missing_ok)
				PG_RETURN_BOOL(false);
			ereport(ERROR,
					(errcode(ERRCODE_UNDEFINED_TABLE),
					 errmsg("relation \"%s\" does not exist", name)));
		}
		if (exclusive && !has_privs_of_role(userid, target.owner))
			aclcheck_error(ACLCHECK_NOT_OWNER, OBJECT_TABLE, target.name);
	}

	/*
	 * The exclusive lock is taken to drop triggers or constraints.  Row
	 * events this transaction has queued for the table (deferred checks)
	 * would then find their trigger gone and fail with an internal error at
	 * commit; refuse now, as ALTER TABLE does.
	 */
	locked = list_make1_oid(relid);
	if (recurse)
		locked = find_all_inheritors(relid, lockmode, NULL);
	if (exclusive || recurse)
	{
		ListCell   *lc;

		/* the scans we merely keep at hand do not count */
		objects_release_idle_scans();
		foreach(lc, locked)
		{
			Oid			member = lfirst_oid(lc);
			Relation	rel = table_open(member, NoLock);

			/*
			 * A statement under way, from which we are called, would go on
			 * writing rows without the triggers that are to be created.
			 */
			if (rel->rd_refcnt > (rel->rd_isnailed ? 2 : 1))
				ereport(ERROR,
						(errcode(ERRCODE_OBJECT_IN_USE),
						 errmsg("cannot change \"%s\" because it is being used by active queries in this session",
								RelationGetRelationName(rel))));
			table_close(rel, NoLock);
			if (exclusive && AfterTriggerPendingOnRel(member))
				ereport(ERROR,
						(errcode(ERRCODE_OBJECT_IN_USE),
						 errmsg("cannot change \"%s\" because it has pending trigger events",
								get_rel_name(member))));
		}
	}
	list_free(locked);
	PG_RETURN_BOOL(true);
}

/*
 * objects.pin_table(tbl regclass) RETURNS boolean
 *
 * The weakest lock (ACCESS SHARE), by OID, until the end of the transaction:
 * for code that reads a table's triggers and acts on what it found.  It
 * keeps out the commands that take the table exclusively to change its
 * declarations (reference(), unreference()), and nothing else.  Open to
 * roles that hold any privilege on the table; for others it takes no lock
 * and returns false (PostgreSQL's own recursion to child tables asks for no
 * privilege either, so that must not fail a command that has nothing to
 * change there).
 */
PG_FUNCTION_INFO_V1(objects_pin_table);
Datum
objects_pin_table(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OID(0);
	Oid			userid = GetUserId();
	LockTarget	target;

	lock_target_read(relid, &target);
	if (!target.exists)
		ereport(ERROR,
				(errcode(ERRCODE_UNDEFINED_TABLE),
				 errmsg("relation with OID %u does not exist", relid)));
	if (target.relkind != RELKIND_RELATION &&
		target.relkind != RELKIND_PARTITIONED_TABLE &&
		target.relkind != RELKIND_FOREIGN_TABLE)
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("\"%s\" is not a table", target.name)));
	if (!has_privs_of_role(userid, target.owner))
	{
		static const AclMode enough[] = {ACL_SELECT, ACL_INSERT, ACL_UPDATE,
			ACL_DELETE, ACL_TRUNCATE, ACL_REFERENCES, ACL_TRIGGER
#if PG_VERSION_NUM >= 170000
			,ACL_MAINTAIN
#endif
		};
		bool		allowed = false;

		for (size_t i = 0; i < lengthof(enough) && !allowed; i++)
		{
			bool		is_missing = false;

			allowed = pg_class_aclcheck_ext(relid, userid, enough[i],
											&is_missing) == ACLCHECK_OK || is_missing;
		}
		if (!allowed)
			PG_RETURN_BOOL(false);
	}
	LockRelationOid(relid, AccessShareLock);
	if (!SearchSysCacheExists1(RELOID, ObjectIdGetDatum(relid)))
	{
		UnlockRelationOid(relid, AccessShareLock);
		ereport(ERROR,
				(errcode(ERRCODE_UNDEFINED_TABLE),
				 errmsg("relation \"%s\" does not exist", target.name)));
	}
	PG_RETURN_BOOL(true);
}

/*
 * Open a table whose OID came from a caller, who may be racing with a DROP:
 * report a table that has gone as what it is, not as an internal error.
 */
Relation
objects_table_open(Oid relid, LOCKMODE lockmode)
{
	Relation	rel = try_table_open(relid, lockmode);

	if (rel == NULL)
		ereport(ERROR,
				(errcode(ERRCODE_UNDEFINED_TABLE),
				 errmsg("relation with OID %u does not exist", relid)));
	return rel;
}

/*
 * Open a table that the calling trigger's statement is writing to.  The
 * function below answers a question about its rows without asking for a
 * privilege, so it does it for tables under change by this transaction only.
 */
static Relation
open_written_table(Oid relid)
{
	Relation	rel = try_table_open(relid, AccessShareLock);

	if (rel == NULL || rel->rd_rel->relkind != RELKIND_RELATION ||
		!CheckRelationLockedByMe(rel, RowExclusiveLock, true))
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("this function is for use in triggers of the table it is asked about")));
	return rel;
}

PG_FUNCTION_INFO_V1(objects_holds_rows);

/* holds_rows(tbl regclass) -> boolean: does this very table have any row now? */
Datum
objects_holds_rows(PG_FUNCTION_ARGS)
{
	Relation	rel = open_written_table(PG_GETARG_OID(0));
	TupleTableSlot *slot = table_slot_create(rel, NULL);
	TableScanDesc scan;
	bool		result;

#if PG_VERSION_NUM >= 190000
	scan = table_beginscan(rel, SnapshotSelf, 0, NULL, SO_NONE);
#else
	scan = table_beginscan(rel, SnapshotSelf, 0, NULL);
#endif
	result = table_scan_getnextslot(scan, ForwardScanDirection, slot);
	table_endscan(scan);
	ExecDropSingleTupleTableSlot(slot);
	table_close(rel, AccessShareLock);
	PG_RETURN_BOOL(result);
}

/*
 * What an ALTER TABLE did, for the event trigger, which can see it only
 * afterwards: the commands PostgreSQL has collected while carrying it out.
 */
static List *
altered_with(FunctionCallInfo fcinfo, int nsubtypes, const AlterTableType *subtypes)
{
	CollectedCommand *cmd = (CollectedCommand *) PG_GETARG_POINTER(0);
	List	   *result = NIL;
	ListCell   *lc;

	if (cmd->type != SCT_AlterTable)
		return NIL;
	foreach(lc, cmd->d.alterTable.subcmds)
	{
		Node	   *node = ((CollectedATSubcmd *) lfirst(lc))->parsetree;

		if (node == NULL || !IsA(node, AlterTableCmd))
			continue;
		for (int i = 0; i < nsubtypes; i++)
			if (((AlterTableCmd *) node)->subtype == subtypes[i])
				result = lappend(result, node);
	}
	return result;
}

/*
 * Did the row version of pg_inherits exist until this transaction, or does it
 * exist still?  (One that another transaction removed is of no interest, nor
 * is what never came to be.)
 */
static bool
was_there_before(HeapTuple tup)
{
	HeapTupleHeader hdr = tup->t_data;
	TransactionId xid;

	if (!HeapTupleHeaderXminFrozen(hdr))
	{
		xid = HeapTupleHeaderGetXmin(hdr);
		if (!TransactionIdIsCurrentTransactionId(xid) && !TransactionIdDidCommit(xid))
			return false;
	}
	if ((hdr->t_infomask & HEAP_XMAX_INVALID) != 0 || HEAP_XMAX_IS_LOCKED_ONLY(hdr->t_infomask))
		return true;
	xid = HeapTupleHeaderGetUpdateXid(hdr);
	return TransactionIdIsCurrentTransactionId(xid) || !TransactionIdDidCommit(xid);
}

/*
 * The parents the table has or had when this transaction began, or at any
 * time since: read past the visibility rules, since what a DROP TABLE or
 * ALTER TABLE ... NO INHERIT has just removed from pg_inherits is still
 * there until long after the transaction ends.  The table itself may be gone.
 */
static List *
former_parents(Oid relid)
{
	Relation	inherits = table_open(InheritsRelationId, AccessShareLock);
	List	   *result = NIL;
	ScanKeyData key;
	SysScanDesc scan;
	HeapTuple	tup;

	ScanKeyInit(&key, Anum_pg_inherits_inhrelid, BTEqualStrategyNumber, F_OIDEQ,
				ObjectIdGetDatum(relid));
	scan = systable_beginscan(inherits, InheritsRelidSeqnoIndexId, true, SnapshotAny, 1, &key);
	while (HeapTupleIsValid(tup = systable_getnext(scan)))
		if (was_there_before(tup))
			result = list_append_unique_oid(result, ((Form_pg_inherits) GETSTRUCT(tup))->inhparent);
	systable_endscan(scan);
	table_close(inherits, AccessShareLock);
	return result;
}

/* The same for all the tables above it, itself included. */
List *
objects_former_superclasses(Oid relid)
{
	List	   *result = list_make1_oid(relid);

	/* the list grows while we go through it */
	for (int i = 0; i < list_length(result); i++)
		result = list_concat_unique_oid(result, former_parents(list_nth_oid(result, i)));
	return result;
}

static bool
has_parent(Oid relid, Oid parent)
{
	Relation	inherits = table_open(InheritsRelationId, AccessShareLock);
	bool		result = false;
	ScanKeyData key;
	SysScanDesc scan;
	HeapTuple	tup;

	ScanKeyInit(&key, Anum_pg_inherits_inhrelid, BTEqualStrategyNumber, F_OIDEQ,
				ObjectIdGetDatum(relid));
	scan = systable_beginscan(inherits, InheritsRelidSeqnoIndexId, true, NULL, 1, &key);
	while (!result && HeapTupleIsValid(tup = systable_getnext(scan)))
		result = ((Form_pg_inherits) GETSTRUCT(tup))->inhparent == parent;
	systable_endscan(scan);
	table_close(inherits, AccessShareLock);
	return result;
}

static bool
is_class(Oid relid)
{
	Relation	rel = try_relation_open(relid, AccessShareLock);
	bool		result;

	if (rel == NULL)
		return false;
	result = objects_class_info(rel)->self_attno != 0;
	relation_close(rel, AccessShareLock);
	return result;
}

PG_FUNCTION_INFO_V1(objects_leaves_class);

/* leaves_class(pg_ddl_command) -> boolean: ALTER TABLE ... NO INHERIT cls */
Datum
objects_leaves_class(PG_FUNCTION_ARGS)
{
	static const AlterTableType subtypes[] = {AT_DropInherit};
	CollectedCommand *cmd = (CollectedCommand *) PG_GETARG_POINTER(0);
	Oid			relid;
	List	   *parents;
	ListCell   *lc;

	if (altered_with(fcinfo, lengthof(subtypes), subtypes) == NIL)
		PG_RETURN_BOOL(false);
	relid = cmd->d.alterTable.objectId;
	parents = former_parents(relid);
	foreach(lc, parents)
	{
		Oid			parent = lfirst_oid(lc);

		if (!SearchSysCacheExists1(RELOID, ObjectIdGetDatum(parent)) ||
			has_parent(relid, parent))
			continue;
		if (is_class(parent))
			PG_RETURN_BOOL(true);
	}
	PG_RETURN_BOOL(false);
}

PG_FUNCTION_INFO_V1(objects_changes_owner);

/* changes_owner(pg_ddl_command) -> boolean: ALTER TABLE ... OWNER TO */
Datum
objects_changes_owner(PG_FUNCTION_ARGS)
{
	static const AlterTableType subtypes[] = {AT_ChangeOwner};

	PG_RETURN_BOOL(altered_with(fcinfo, lengthof(subtypes), subtypes) != NIL);
}

/* Announce a change of the function that there was not. */
static void
invalidate_function(Relation pg_proc, Oid funcid)
{
	HeapTuple	tup = SearchSysCache1(PROCOID, ObjectIdGetDatum(funcid));

	if (!HeapTupleIsValid(tup))
		return;
	CacheInvalidateHeapTuple(pg_proc, tup, NULL);
	ReleaseSysCache(tup);
}

PG_FUNCTION_INFO_V1(objects_replan_dereferences);

/*
 * replan_dereferences(tbl regclass)
 *
 * A cached query notices that a table it names has changed, and is analyzed
 * again.  One that merely dereferences a class does not name the table; what
 * it does depend on are the functions it calls, so that is where the news is
 * made to come from: the function behind the class's cast, and deref().
 *
 * Nothing happens for a table that is gone or somebody else's: a command that
 * changed it took being its owner.
 */
Datum
objects_replan_dereferences(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OID(0);
	LockTarget	target;
	Relation	pg_proc;
	HeapTuple	tup;

	/* invalidations are written to the WAL; a standby gets the primary's */
	PreventCommandDuringRecovery("objects.replan_dereferences()");
	lock_target_read(relid, &target);
	if (!target.exists || !has_privs_of_role(GetUserId(), target.owner))
		PG_RETURN_VOID();
	pg_proc = table_open(ProcedureRelationId, AccessShareLock);
	invalidate_function(pg_proc, objects_deref_func_oid());
	tup = SearchSysCache2(CASTSOURCETARGET, ObjectIdGetDatum(objects_ref_type_oid()),
						  ObjectIdGetDatum(get_rel_type_id(relid)));
	if (HeapTupleIsValid(tup))
	{
		Oid			castfunc = ((Form_pg_cast) GETSTRUCT(tup))->castfunc;

		ReleaseSysCache(tup);
		if (OidIsValid(castfunc))
			invalidate_function(pg_proc, castfunc);
	}
	table_close(pg_proc, AccessShareLock);

	/*
	 * Take the invalidations in, as after any catalog change: a
	 * subtransaction cannot start while some are waiting.
	 */
	(void) GetCurrentCommandId(true);
	CommandCounterIncrement();
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(objects_recomputed_columns);

/*
 * recomputed_columns(pg_ddl_command) -> name[]: the columns whose stored
 * values an ALTER TABLE has replaced or removed without any trigger firing.
 */
Datum
objects_recomputed_columns(PG_FUNCTION_ARGS)
{
	static const AlterTableType subtypes[] = {
		AT_AlterColumnType, AT_DropColumn,
#if PG_VERSION_NUM >= 170000
		AT_SetExpression,
#endif
	};
	List	   *cmds = altered_with(fcinfo, lengthof(subtypes), subtypes);
	Datum	   *names = (Datum *) palloc(sizeof(Datum) * Max(list_length(cmds), 1));
	int			n = 0;
	ListCell   *lc;

	foreach(lc, cmds)
	{
		AlterTableCmd *cmd = (AlterTableCmd *) lfirst(lc);

		if (cmd->name != NULL)
			names[n++] = DirectFunctionCall1(namein, CStringGetDatum(cmd->name));
	}
	PG_RETURN_ARRAYTYPE_P(construct_array_builtin(names, n, NAMEOID));
}
