/*
 * pg_objects.h
 *
 * Object identity, typed references and hierarchy-wide constraints for
 * PostgreSQL table inheritance.
 */
#ifndef PG_OBJECTS_H
#define PG_OBJECTS_H

#include "postgres.h"
#include "fmgr.h"
#include "access/attnum.h"
#include "nodes/pg_list.h"
#include "storage/lockdefs.h"
#include "utils/relcache.h"

#define OBJECTS_SCHEMA "objects"

/*
 * A reference to an object (a row of a class table).
 *
 * relid is the OID of the table that physically holds the row, i.e. the
 * object's most specific class.  A row never migrates between tables, so the
 * class is an immutable property of the object, and two tables of the same
 * hierarchy can never issue the same reference.  The 64-bit id is split in
 * two halves so that the type has int4 alignment and occupies exactly 12
 * bytes on disk.
 */
typedef struct ObjRef
{
	Oid			relid;
	uint32		id_hi;
	uint32		id_lo;
} ObjRef;

#define DatumGetObjRefP(d)		((ObjRef *) DatumGetPointer(d))
#define PG_GETARG_OBJREF_P(n)	DatumGetObjRefP(PG_GETARG_DATUM(n))
#define PG_RETURN_OBJREF_P(x)	PG_RETURN_POINTER(x)

static inline int64
objref_id(const ObjRef *r)
{
	return (int64) (((uint64) r->id_hi << 32) | (uint64) r->id_lo);
}

static inline void
objref_set(ObjRef *r, Oid relid, int64 id)
{
	r->relid = relid;
	r->id_hi = (uint32) ((uint64) id >> 32);
	r->id_lo = (uint32) ((uint64) id & 0xFFFFFFFF);
}

static inline int
objref_cmp(const ObjRef *a, const ObjRef *b)
{
	int64		ia,
				ib;

	if (a->relid != b->relid)
		return (a->relid < b->relid) ? -1 : 1;
	ia = objref_id(a);
	ib = objref_id(b);
	if (ia != ib)
		return (ia < ib) ? -1 : 1;
	return 0;
}

/* ---- classinfo.c ---- */

/* What we know about a table that holds objects. */
typedef struct ClassInfo
{
	Oid			relid;			/* hash key */
	uint64		generation;		/* changes whenever the entry is rebuilt */
	AttrNumber	self_attno;		/* identity column, or 0 if not a class */
	Oid			self_index;		/* unique index on it, or InvalidOid */
	Oid			eq_proc;		/* equality function for index scan keys */
} ClassInfo;

extern void objects_cache_init(void);
extern Oid	objects_ref_type_oid(void);
extern Oid	objects_is_self_func_oid(void);
extern Oid	objects_is_of_func_oid(void);
extern Oid	objects_deref_func_oid(void);
extern ClassInfo *objects_class_info(Relation rel);
extern uint64 objects_class_generation(Relation rel);
extern uint64 objects_invalidations(void);
extern bool objects_is_subclass(Oid relid, Oid ancestor);
extern List *objects_all_inheritors(Oid relid);
extern Relation objects_table_open(Oid relid, LOCKMODE lockmode);

/* ---- ri.c ---- */
extern Oid	objects_column_scope(Oid relid, AttrNumber attno);

/* ---- util.c ---- */
extern List *objects_former_superclasses(Oid relid);

/* ---- deref.c ---- */
extern void objects_release_idle_scans(void);
extern void objects_deref_init(void);

/* ---- rewrite.c ---- */
extern void objects_rewrite_init(void);

#endif							/* PG_OBJECTS_H */
