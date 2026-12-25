/*
 * ref.c
 *
 * The "ref" data type: a typed, system-wide object reference.
 *
 * Text form is  <table>:<id>,  where <table> is printed and parsed exactly
 * like a regclass value.  Because the text form is symbolic, references
 * survive dump/restore even though table OIDs do not.
 */
#include "pg_objects.h"

#include "common/hashfn.h"
#include "libpq/pqformat.h"
#include "nodes/miscnodes.h"
#include "replication/logicalworker.h"
#include "utils/builtins.h"
#include "utils/syscache.h"
#include "utils/fmgrprotos.h"
#include "utils/sortsupport.h"

PG_MODULE_MAGIC;

PG_FUNCTION_INFO_V1(objref_in);
PG_FUNCTION_INFO_V1(objref_out);
PG_FUNCTION_INFO_V1(objref_recv);
PG_FUNCTION_INFO_V1(objref_send);
PG_FUNCTION_INFO_V1(objref_make);
PG_FUNCTION_INFO_V1(objref_class);
PG_FUNCTION_INFO_V1(objref_get_id);
PG_FUNCTION_INFO_V1(objref_is_self);
PG_FUNCTION_INFO_V1(objref_is_of);
PG_FUNCTION_INFO_V1(objref_eq);
PG_FUNCTION_INFO_V1(objref_ne);
PG_FUNCTION_INFO_V1(objref_lt);
PG_FUNCTION_INFO_V1(objref_le);
PG_FUNCTION_INFO_V1(objref_gt);
PG_FUNCTION_INFO_V1(objref_ge);
PG_FUNCTION_INFO_V1(objref_btcmp);
PG_FUNCTION_INFO_V1(objref_sortsupport);
PG_FUNCTION_INFO_V1(objref_larger);
PG_FUNCTION_INFO_V1(objref_smaller);
PG_FUNCTION_INFO_V1(objref_hash);
PG_FUNCTION_INFO_V1(objref_hash_extended);

void		_PG_init(void);

void
_PG_init(void)
{
	objects_cache_init();
	objects_deref_init();
	objects_rewrite_init();
}

Datum
objref_in(PG_FUNCTION_ARGS)
{
	char	   *str = PG_GETARG_CSTRING(0);
	Node	   *escontext = fcinfo->context;
	char	   *colon = strrchr(str, ':');
	char	   *relname;
	Datum		relid_datum;
	int64		id;
	ObjRef	   *result;

	if (colon == NULL || colon == str || colon[1] == '\0')
		ereturn(escontext, (Datum) 0,
				(errcode(ERRCODE_INVALID_TEXT_REPRESENTATION),
				 errmsg("invalid input syntax for type %s: \"%s\"", "ref", str),
				 errhint("A reference is written as <table>:<id>.")));

	relname = pnstrdup(str, colon - str);

	/*
	 * A table is named, never numbered: an OID means nothing in another
	 * database, which is where a dump is restored, and there it could
	 * happen to be the OID of some unrelated table.  The one exception is
	 * 0, the way a reference into a table that no longer exists is written.
	 */
	if (strspn(relname, "0123456789") == strlen(relname))
	{
		if (strcmp(relname, "0") != 0)
			ereturn(escontext, (Datum) 0,
					(errcode(ERRCODE_INVALID_TEXT_REPRESENTATION),
					 errmsg("invalid input syntax for type %s: \"%s\"", "ref", str),
					 errhint("Name the table; 0 stands for a table that no longer exists.")));
		relid_datum = ObjectIdGetDatum(InvalidOid);
	}
	else if (!DirectInputFunctionCallSafe(regclassin, relname, InvalidOid, -1,
										  escontext, &relid_datum))
		PG_RETURN_NULL();

	id = pg_strtoint64_safe(colon + 1, escontext);
	if (SOFT_ERROR_OCCURRED(escontext))
		PG_RETURN_NULL();

	result = (ObjRef *) palloc(sizeof(ObjRef));
	objref_set(result, DatumGetObjectId(relid_datum), id);
	PG_RETURN_OBJREF_P(result);
}

Datum
objref_out(PG_FUNCTION_ARGS)
{
	ObjRef	   *ref = PG_GETARG_OBJREF_P(0);
	char	   *relname;

	/* see objref_in() for why a vanished table is not shown by its OID */
	if (!SearchSysCacheExists1(RELOID, ObjectIdGetDatum(ref->relid)))
		PG_RETURN_CSTRING(psprintf("0:" INT64_FORMAT, objref_id(ref)));
	relname = DatumGetCString(DirectFunctionCall1(regclassout,
												  ObjectIdGetDatum(ref->relid)));
	/* dropped just now: regclassout() falls back to the bare OID */
	if (relname[0] != '\0' && strspn(relname, "0123456789") == strlen(relname))
		PG_RETURN_CSTRING(psprintf("0:" INT64_FORMAT, objref_id(ref)));
	PG_RETURN_CSTRING(psprintf("%s:" INT64_FORMAT, relname, objref_id(ref)));
}

Datum
objref_recv(PG_FUNCTION_ARGS)
{
	StringInfo	buf = (StringInfo) PG_GETARG_POINTER(0);
	int			nbytes;
	char	   *str = pq_getmsgtext(buf, buf->len - buf->cursor, &nbytes);

	/*
	 * The binary form is the text form: a table OID means nothing in another
	 * database, which is where binary COPY and replication send it.
	 */
	return DirectFunctionCall1(objref_in, CStringGetDatum(str));
}

Datum
objref_send(PG_FUNCTION_ARGS)
{
	ObjRef	   *ref = PG_GETARG_OBJREF_P(0);
	StringInfoData buf;

	char	   *str = DatumGetCString(DirectFunctionCall1(objref_out,
														  PointerGetDatum(ref)));

	pq_begintypsend(&buf);
	pq_sendtext(&buf, str, strlen(str));
	PG_RETURN_BYTEA_P(pq_endtypsend(&buf));
}

/* make_ref(regclass, bigint) */
Datum
objref_make(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OID(0);
	ObjRef	   *result;

	/*
	 * As in objref_in(): a reference names an existing table, or 0 for one
	 * that is gone.  An OID that is merely unused today could become some
	 * unrelated table tomorrow.
	 */
	if (OidIsValid(relid) && !SearchSysCacheExists1(RELOID, ObjectIdGetDatum(relid)))
		ereport(ERROR,
				(errcode(ERRCODE_UNDEFINED_TABLE),
				 errmsg("relation with OID %u does not exist", relid)));
	result = (ObjRef *) palloc(sizeof(ObjRef));
	objref_set(result, relid, PG_GETARG_INT64(1));
	PG_RETURN_OBJREF_P(result);
}

/* ref_class(ref) -> regclass: the object's most specific class */
Datum
objref_class(PG_FUNCTION_ARGS)
{
	PG_RETURN_OID(PG_GETARG_OBJREF_P(0)->relid);
}

/* ref_id(ref) -> bigint */
Datum
objref_get_id(PG_FUNCTION_ARGS)
{
	PG_RETURN_INT64(objref_id(PG_GETARG_OBJREF_P(0)));
}

/*
 * ref_is_self(ref, tableoid): does the reference name a row of exactly this
 * table?  Used in the inherited identity CHECK constraint, which is what
 * makes identities unforgeable and therefore unique across a hierarchy.
 */
Datum
objref_is_self(PG_FUNCTION_ARGS)
{
	Oid			tableoid = PG_GETARG_OID(1);

	/*
	 * The apply worker of a subscription checks the constraints of a row it
	 * replicates without telling which table the row is for: tableoid is 0
	 * there.  The publisher has checked the row, and the reference named its
	 * table when it was read in.  Nowhere else is that an answer.
	 */
	if (!OidIsValid(tableoid) && IsLogicalWorker())
		PG_RETURN_BOOL(true);
	PG_RETURN_BOOL(PG_GETARG_OBJREF_P(0)->relid == tableoid);
}

/* is_of(ref, regclass): is the object an instance of the class or a subclass? */
Datum
objref_is_of(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OBJREF_P(0)->relid;

	/*
	 * A scope says which classes a column may reference.  A reference into
	 * a table that no longer exists references no class at all: it dangles,
	 * which is for the existence check to refuse, where there is one.  It
	 * must not fail the scope, or rows that were valid when written would
	 * violate their CHECK constraint as soon as a subclass is dropped, and
	 * could then be neither updated nor restored from a dump.
	 */
	if (!SearchSysCacheExists1(RELOID, ObjectIdGetDatum(relid)))
		PG_RETURN_BOOL(true);
	PG_RETURN_BOOL(objects_is_subclass(relid, PG_GETARG_OID(1)));
}

#define OBJREF_CMP_FUNC(name, op) \
Datum \
name(PG_FUNCTION_ARGS) \
{ \
	PG_RETURN_BOOL(objref_cmp(PG_GETARG_OBJREF_P(0), PG_GETARG_OBJREF_P(1)) op 0); \
}

OBJREF_CMP_FUNC(objref_eq, ==)
OBJREF_CMP_FUNC(objref_ne, !=)
OBJREF_CMP_FUNC(objref_lt, <)
OBJREF_CMP_FUNC(objref_le, <=)
OBJREF_CMP_FUNC(objref_gt, >)
OBJREF_CMP_FUNC(objref_ge, >=)

Datum
objref_btcmp(PG_FUNCTION_ARGS)
{
	PG_RETURN_INT32(objref_cmp(PG_GETARG_OBJREF_P(0), PG_GETARG_OBJREF_P(1)));
}

static int
objref_fastcmp(Datum x, Datum y, SortSupport ssup)
{
	return objref_cmp(DatumGetObjRefP(x), DatumGetObjRefP(y));
}

Datum
objref_sortsupport(PG_FUNCTION_ARGS)
{
	SortSupport ssup = (SortSupport) PG_GETARG_POINTER(0);

	ssup->comparator = objref_fastcmp;
	PG_RETURN_VOID();
}

Datum
objref_hash(PG_FUNCTION_ARGS)
{
	return hash_any((const unsigned char *) PG_GETARG_OBJREF_P(0), sizeof(ObjRef));
}

Datum
objref_hash_extended(PG_FUNCTION_ARGS)
{
	return hash_any_extended((const unsigned char *) PG_GETARG_OBJREF_P(0),
							 sizeof(ObjRef), PG_GETARG_INT64(1));
}

Datum
objref_larger(PG_FUNCTION_ARGS)
{
	ObjRef	   *a = PG_GETARG_OBJREF_P(0);
	ObjRef	   *b = PG_GETARG_OBJREF_P(1);

	PG_RETURN_OBJREF_P(objref_cmp(a, b) >= 0 ? a : b);
}

Datum
objref_smaller(PG_FUNCTION_ARGS)
{
	ObjRef	   *a = PG_GETARG_OBJREF_P(0);
	ObjRef	   *b = PG_GETARG_OBJREF_P(1);

	PG_RETURN_OBJREF_P(objref_cmp(a, b) <= 0 ? a : b);
}

/* IS DISTINCT FROM as a function, for trigger WHEN clauses */
PG_FUNCTION_INFO_V1(objects_ref_distinct);
Datum
objects_ref_distinct(PG_FUNCTION_ARGS)
{
	if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
		PG_RETURN_BOOL(PG_ARGISNULL(0) != PG_ARGISNULL(1));
	PG_RETURN_BOOL(objref_cmp(DatumGetObjRefP(PG_GETARG_DATUM(0)),
							  DatumGetObjRefP(PG_GETARG_DATUM(1))) != 0);
}
