/* pg_objects--1.1.sql */

\echo Use "CREATE EXTENSION pg_objects" to load this file. \quit

------------------------------------------------------------------------
-- The ref type
------------------------------------------------------------------------

CREATE TYPE ref;

CREATE FUNCTION ref_in(cstring) RETURNS ref
	AS 'MODULE_PATHNAME', 'objref_in' LANGUAGE C STABLE STRICT PARALLEL SAFE;
CREATE FUNCTION ref_out(ref) RETURNS cstring
	AS 'MODULE_PATHNAME', 'objref_out' LANGUAGE C STABLE STRICT PARALLEL SAFE;
CREATE FUNCTION ref_recv(internal) RETURNS ref
	AS 'MODULE_PATHNAME', 'objref_recv' LANGUAGE C STABLE STRICT PARALLEL SAFE;
CREATE FUNCTION ref_send(ref) RETURNS bytea
	AS 'MODULE_PATHNAME', 'objref_send' LANGUAGE C STABLE STRICT PARALLEL SAFE;

CREATE TYPE ref (
	INPUT = ref_in,
	OUTPUT = ref_out,
	RECEIVE = ref_recv,
	SEND = ref_send,
	INTERNALLENGTH = 12,
	ALIGNMENT = int4,
	STORAGE = plain
);

COMMENT ON TYPE ref IS 'reference to an object: a row of a class table, written <table>:<id>';

CREATE FUNCTION make_ref(regclass, bigint) RETURNS ref
	AS 'MODULE_PATHNAME', 'objref_make' LANGUAGE C STABLE STRICT PARALLEL SAFE;
CREATE FUNCTION ref_class(ref) RETURNS regclass
	AS 'MODULE_PATHNAME', 'objref_class' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE LEAKPROOF;
CREATE FUNCTION ref_id(ref) RETURNS bigint
	AS 'MODULE_PATHNAME', 'objref_get_id' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE LEAKPROOF;
CREATE FUNCTION ref_is_self(ref, oid) RETURNS boolean
	AS 'MODULE_PATHNAME', 'objref_is_self' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE LEAKPROOF;
CREATE FUNCTION is_of(ref, regclass) RETURNS boolean
	AS 'MODULE_PATHNAME', 'objref_is_of' LANGUAGE C STABLE STRICT PARALLEL SAFE;

COMMENT ON FUNCTION ref_class(ref) IS 'most specific class (table) of the referenced object';
COMMENT ON FUNCTION is_of(ref, regclass) IS 'is the referenced object an instance of the class or of one of its subclasses? (also true for a reference into a table that no longer exists, which belongs to no class)';

CREATE FUNCTION ref_eq(ref, ref) RETURNS boolean
	AS 'MODULE_PATHNAME', 'objref_eq' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE LEAKPROOF;
CREATE FUNCTION ref_ne(ref, ref) RETURNS boolean
	AS 'MODULE_PATHNAME', 'objref_ne' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE LEAKPROOF;
CREATE FUNCTION ref_lt(ref, ref) RETURNS boolean
	AS 'MODULE_PATHNAME', 'objref_lt' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE LEAKPROOF;
CREATE FUNCTION ref_le(ref, ref) RETURNS boolean
	AS 'MODULE_PATHNAME', 'objref_le' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE LEAKPROOF;
CREATE FUNCTION ref_gt(ref, ref) RETURNS boolean
	AS 'MODULE_PATHNAME', 'objref_gt' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE LEAKPROOF;
CREATE FUNCTION ref_ge(ref, ref) RETURNS boolean
	AS 'MODULE_PATHNAME', 'objref_ge' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE LEAKPROOF;
CREATE FUNCTION ref_cmp(ref, ref) RETURNS integer
	AS 'MODULE_PATHNAME', 'objref_btcmp' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE LEAKPROOF;
CREATE FUNCTION ref_sortsupport(internal) RETURNS void
	AS 'MODULE_PATHNAME', 'objref_sortsupport' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
CREATE FUNCTION ref_hash(ref) RETURNS integer
	AS 'MODULE_PATHNAME', 'objref_hash' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE LEAKPROOF;
CREATE FUNCTION ref_hash_extended(ref, bigint) RETURNS bigint
	AS 'MODULE_PATHNAME', 'objref_hash_extended' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE LEAKPROOF;

CREATE OPERATOR = (LEFTARG = ref, RIGHTARG = ref, FUNCTION = ref_eq,
	COMMUTATOR = =, NEGATOR = <>, RESTRICT = eqsel, JOIN = eqjoinsel, HASHES, MERGES);
CREATE OPERATOR <> (LEFTARG = ref, RIGHTARG = ref, FUNCTION = ref_ne,
	COMMUTATOR = <>, NEGATOR = =, RESTRICT = neqsel, JOIN = neqjoinsel);
CREATE OPERATOR < (LEFTARG = ref, RIGHTARG = ref, FUNCTION = ref_lt,
	COMMUTATOR = >, NEGATOR = >=, RESTRICT = scalarltsel, JOIN = scalarltjoinsel);
CREATE OPERATOR <= (LEFTARG = ref, RIGHTARG = ref, FUNCTION = ref_le,
	COMMUTATOR = >=, NEGATOR = >, RESTRICT = scalarlesel, JOIN = scalarlejoinsel);
CREATE OPERATOR > (LEFTARG = ref, RIGHTARG = ref, FUNCTION = ref_gt,
	COMMUTATOR = <, NEGATOR = <=, RESTRICT = scalargtsel, JOIN = scalargtjoinsel);
CREATE OPERATOR >= (LEFTARG = ref, RIGHTARG = ref, FUNCTION = ref_ge,
	COMMUTATOR = <=, NEGATOR = <, RESTRICT = scalargesel, JOIN = scalargejoinsel);

CREATE OPERATOR CLASS ref_ops DEFAULT FOR TYPE ref USING btree AS
	OPERATOR 1 <,
	OPERATOR 2 <=,
	OPERATOR 3 =,
	OPERATOR 4 >=,
	OPERATOR 5 >,
	FUNCTION 1 ref_cmp(ref, ref),
	FUNCTION 2 ref_sortsupport(internal);

CREATE OPERATOR CLASS ref_hash_ops DEFAULT FOR TYPE ref USING hash AS
	OPERATOR 1 =,
	FUNCTION 1 ref_hash(ref),
	FUNCTION 2 ref_hash_extended(ref, bigint);

CREATE FUNCTION ref_distinct(ref, ref) RETURNS boolean
	AS 'MODULE_PATHNAME', 'objects_ref_distinct' LANGUAGE C IMMUTABLE PARALLEL SAFE;
COMMENT ON FUNCTION ref_distinct(ref, ref) IS 'IS DISTINCT FROM for references, usable where the schema is not on the search path';

CREATE FUNCTION ref_larger(ref, ref) RETURNS ref
	AS 'MODULE_PATHNAME', 'objref_larger' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
CREATE FUNCTION ref_smaller(ref, ref) RETURNS ref
	AS 'MODULE_PATHNAME', 'objref_smaller' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
CREATE AGGREGATE max(ref) (SFUNC = ref_larger, STYPE = ref, COMBINEFUNC = ref_larger, SORTOP = >, PARALLEL = SAFE);
CREATE AGGREGATE min(ref) (SFUNC = ref_smaller, STYPE = ref, COMBINEFUNC = ref_smaller, SORTOP = <, PARALLEL = SAFE);

------------------------------------------------------------------------
-- Following references
------------------------------------------------------------------------

-- COST 100: one dereference is an index probe into cached data.  The planner
-- weighs this against joining the class instead (see pg_objects.deref_join).
CREATE FUNCTION deref(ref, anyelement) RETURNS anyelement
	AS 'MODULE_PATHNAME', 'objref_deref' LANGUAGE C STABLE PARALLEL SAFE COST 100;
COMMENT ON FUNCTION deref(ref, anyelement) IS
	'the referenced object as the row type of the second argument, e.g. deref(r, NULL::person); NULL if dangling or not an instance';

CREATE FUNCTION ref_exists(ref) RETURNS boolean
	AS 'MODULE_PATHNAME', 'objref_exists' LANGUAGE C STABLE STRICT PARALLEL SAFE COST 100;
CREATE FUNCTION ref_follow(ref, text) RETURNS ref
	AS 'MODULE_PATHNAME', 'objref_follow' LANGUAGE C STABLE STRICT PARALLEL SAFE COST 100;
CREATE FUNCTION ref_get_text(ref, text) RETURNS text
	AS 'MODULE_PATHNAME', 'objref_get_text' LANGUAGE C STABLE STRICT PARALLEL SAFE COST 100;
CREATE FUNCTION to_json(ref) RETURNS json
	AS 'MODULE_PATHNAME', 'objref_to_json' LANGUAGE C STABLE STRICT PARALLEL SAFE COST 100;
COMMENT ON FUNCTION to_json(ref) IS 'the referenced object with all attributes of its most specific class';

CREATE OPERATOR -> (LEFTARG = ref, RIGHTARG = text, FUNCTION = ref_follow);
CREATE OPERATOR ->> (LEFTARG = ref, RIGHTARG = text, FUNCTION = ref_get_text);
COMMENT ON OPERATOR -> (ref, text) IS 'follow a reference-valued attribute of the referenced object';
COMMENT ON OPERATOR ->> (ref, text) IS 'read an attribute of the referenced object as text';

------------------------------------------------------------------------
-- Classes
------------------------------------------------------------------------

CREATE FUNCTION self_column(regclass) RETURNS name
	AS 'MODULE_PATHNAME', 'objects_self_column' LANGUAGE C STABLE STRICT;
CREATE FUNCTION self_index(regclass) RETURNS regclass
	AS 'MODULE_PATHNAME', 'objects_self_index' LANGUAGE C STABLE STRICT;
CREATE FUNCTION bind_to_class(regprocedure, regclass) RETURNS void
	AS 'MODULE_PATHNAME', 'objects_bind_to_class' LANGUAGE C VOLATILE STRICT;

COMMENT ON FUNCTION self_column(regclass) IS 'identity column of a class table, NULL if the table is not a class';

/*
 * fit_name(prefix, body, suffix, budget): a generated identifier that fits.
 * Identifiers are limited in bytes, not characters, and silent truncation
 * would make two long names collide, so an over-long body is cut on a
 * character boundary and given a hash of the whole.
 */
CREATE FUNCTION fit_name(prefix text, body text, suffix text, budget int DEFAULT 63) RETURNS name
LANGUAGE plpgsql IMMUTABLE STRICT
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
	room int := budget - octet_length(prefix) - octet_length(suffix);
	n int;
BEGIN
	IF octet_length(body) <= room THEN
		RETURN (prefix || body || suffix)::name;
	END IF;
	n := least(length(body), room - 7);
	WHILE n > 0 AND octet_length(left(body, n)) > room - 7 LOOP
		n := n - 1;
	END LOOP;
	RETURN (prefix || left(body, greatest(n, 0)) || '_' || left(md5(body), 6) || suffix)::name;
END;
$$;

CREATE FUNCTION subclasses(regclass) RETURNS SETOF regclass
LANGUAGE sql STABLE
BEGIN ATOMIC
	WITH RECURSIVE sub(relid, depth) AS (
		SELECT $1::oid, 0
		UNION ALL
		SELECT i.inhrelid, sub.depth + 1
		FROM pg_catalog.pg_inherits i JOIN sub ON i.inhparent = sub.relid
	)
	SELECT relid::regclass FROM sub GROUP BY relid ORDER BY min(depth), relid;
END;
COMMENT ON FUNCTION subclasses(regclass) IS 'the table itself and all its inheritance descendants';

CREATE FUNCTION superclasses(regclass) RETURNS SETOF regclass
LANGUAGE sql STABLE
BEGIN ATOMIC
	WITH RECURSIVE sup(relid, depth) AS (
		SELECT $1::oid, 0
		UNION ALL
		SELECT i.inhparent, sup.depth + 1
		FROM pg_catalog.pg_inherits i JOIN sup ON i.inhrelid = sup.relid
	)
	SELECT relid::regclass FROM sup GROUP BY relid ORDER BY min(depth), relid;
END;

CREATE FUNCTION identity_default_ok(regclass) RETURNS boolean
	AS 'MODULE_PATHNAME', 'objects_identity_default_ok' LANGUAGE C STABLE STRICT;

CREATE FUNCTION involved(regclass) RETURNS boolean
	AS 'MODULE_PATHNAME', 'objects_involved' LANGUAGE C VOLATILE STRICT;
COMMENT ON FUNCTION involved(regclass) IS
	'whether the table or one it inherits from is a class or carries pg_objects triggers';

/*
 * The functions below, and the event triggers, read the system catalogs with
 * ordinary queries, which see them through the transaction's snapshot.  Under
 * REPEATABLE READ and SERIALIZABLE that snapshot may predate schema changes
 * other sessions have committed since - changes the command at hand already
 * builds upon, because PostgreSQL itself always works on the current
 * catalogs.  Acting on such a view could, for instance, leave a table out of
 * a key created meanwhile.  So schema changes that concern pg_objects are
 * refused in those transactions.
 */
CREATE FUNCTION require_read_committed() RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
	IF current_setting('transaction_isolation') IN ('repeatable read', 'serializable') THEN
		RAISE EXCEPTION 'schema changes involving classes, references or hierarchy keys need a READ COMMITTED transaction'
			USING ERRCODE = 'feature_not_supported',
				  DETAIL = 'This transaction''s snapshot may predate schema changes committed by other sessions.',
				  HINT = 'Run the command in a transaction of the default isolation level.';
	END IF;
END;
$$;

/*
 * give_to_owner(fn, tbl): make the owner of the table the owner of its cast
 * function.  A member of the owning role may be unable to (the owner needs
 * CREATE on the schema); the function then stays its creator's, who holds all
 * of the owner's rights anyway.
 */
CREATE FUNCTION give_to_owner(fn regprocedure, tbl regclass) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
	owner_name name;
BEGIN
	SELECT r.rolname INTO owner_name
	FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner
	JOIN pg_proc p ON p.oid = fn AND p.proowner <> c.relowner
	WHERE c.oid = tbl;
	IF FOUND THEN
		BEGIN
			EXECUTE format('ALTER FUNCTION %s OWNER TO %I', fn, owner_name);
		EXCEPTION WHEN insufficient_privilege THEN
			NULL;
		END;
	END IF;
END;
$$;

/*
 * warn_of_foreign_cast(tbl): say so if the function that casts references to
 * the class belongs to somebody other than the owner of the table: the table
 * has changed hands, and its former owner had changed the function, or the
 * new owner may not own functions there.
 */
CREATE FUNCTION warn_of_foreign_cast(tbl regclass) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
	r record;
BEGIN
	FOR r IN
		SELECT p.oid::regprocedure AS fn, p.proowner::regrole AS fowner, c.relowner::regrole AS towner
		FROM pg_class c
		JOIN pg_cast ca ON ca.castsource = 'objects.ref'::regtype AND ca.casttarget = c.reltype
		JOIN pg_proc p ON p.oid = ca.castfunc AND p.proowner <> c.relowner
		WHERE c.oid = tbl
	LOOP
		RAISE WARNING 'function %, which casts references to "%", belongs to %, not to the owner of the table, %',
			r.fn, tbl, r.fowner, r.towner
			USING HINT = 'It runs with the rights of whoever follows a reference into the class. Look at what it does; '
						 'to replace it, drop it with CASCADE and run objects.adopt() on the table.';
	END LOOP;
END;
$$;

/*
 * adopt(tbl): give one table of a class hierarchy what inheritance does not
 * propagate: its own identity default, its own unique index, and the cast
 * from ref to its row type.  Idempotent.  Called automatically for new
 * subclasses by the objects_adopt event trigger.
 */
CREATE FUNCTION adopt(tbl regclass) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
	col name := objects.self_column(tbl);
	seq regclass;
	nsp name;
	rel name;
	fn regprocedure;
	body text;
BEGIN
	PERFORM objects.require_read_committed();
	IF col IS NULL THEN
		RAISE EXCEPTION '"%" is not a class', tbl
			USING HINT = 'Use objects.create_class() on the root table of the hierarchy.';
	END IF;

	SELECT n.nspname, c.relname INTO STRICT nsp, rel
	FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
	WHERE c.oid = tbl;

	-- Temporary tables vanish at session end, and unlogged ones are emptied
	-- by crash recovery, without any trigger firing, which would leave
	-- references to their objects dangling.
	IF (SELECT c.relpersistence FROM pg_class c WHERE c.oid = tbl) <> 'p' THEN
		RAISE EXCEPTION 'temporary or unlogged table "%" cannot be a class', rel
			USING ERRCODE = 'feature_not_supported';
	END IF;

	-- A default inherited from the parent would mint identities of the
	-- parent's class.  The identity sequence is the one owned by the
	-- identity column of the root class; a table that has the identity
	-- constraint but is not (yet) part of a hierarchy has none.
	IF NOT objects.identity_default_ok(tbl) THEN
		SELECT d.objid::regclass INTO seq
		FROM objects.superclasses(tbl) AS anc(relid)
		JOIN pg_attribute a ON a.attrelid = anc.relid AND a.attname = col AND NOT a.attisdropped
		JOIN pg_depend d ON d.refclassid = 'pg_class'::regclass AND d.refobjid = a.attrelid
			AND d.refobjsubid = a.attnum AND d.classid = 'pg_class'::regclass AND d.deptype = 'a'
		JOIN pg_class s ON s.oid = d.objid AND s.relkind = 'S'
		LIMIT 1;
		IF seq IS NOT NULL THEN
			EXECUTE format('ALTER TABLE ONLY %s ALTER COLUMN %I SET DEFAULT objects.make_ref(%L::regclass, nextval(%L::regclass))',
						   tbl, col, tbl, seq);
		END IF;
	END IF;

	IF objects.self_index(tbl) IS NULL THEN
		EXECUTE format('ALTER TABLE ONLY %s ADD UNIQUE (%I)', tbl, col);
	END IF;

	-- (ref::tbl) dereferences.  The function body is deliberately a string:
	-- a parsed (SQL-standard) body would record a dependency on the row type
	-- that blocks later ALTER TABLE commands.
	IF NOT EXISTS (SELECT FROM pg_cast c
				   WHERE c.castsource = 'objects.ref'::regtype
					 AND c.casttarget = (SELECT reltype FROM pg_class WHERE oid = tbl)) THEN
		body := format('SELECT objects.deref($1, NULL::%I.%I)', nsp, rel);
		-- The function may be there still if the cast was dropped by hand.
		-- Whoever follows references into the class runs it with their own
		-- rights, so it must be the table owner's, who has that power
		-- already; what anybody else has put there, whatever it does at
		-- the moment, is not used.
		fn := to_regprocedure(format('%I.%I(objects.ref)', nsp, rel));
		IF fn IS NULL THEN
			EXECUTE format('CREATE FUNCTION %I.%I(objects.ref) RETURNS %I.%I LANGUAGE sql STABLE PARALLEL SAFE AS %L',
						   nsp, rel, nsp, rel, body);
			fn := format('%I.%I(objects.ref)', nsp, rel)::regprocedure;
			PERFORM objects.give_to_owner(fn, tbl);
		ELSIF NOT EXISTS (
				SELECT FROM pg_proc p JOIN pg_class c ON c.oid = tbl
				WHERE p.oid = fn AND p.prosrc = body AND p.proowner = c.relowner
				  AND p.prolang = (SELECT l.oid FROM pg_language l WHERE l.lanname = 'sql')
				  AND p.proargnames IS NULL AND p.prorettype = c.reltype
				  AND NOT p.prosecdef AND p.proconfig IS NULL) THEN
			RAISE EXCEPTION 'function % is in the way of the cast to class "%"', fn, tbl
				USING ERRCODE = 'duplicate_function',
					  HINT = 'Drop or rename the function.';
		END IF;
		EXECUTE format('CREATE CAST (objects.ref AS %I.%I) WITH FUNCTION %s', nsp, rel, fn);
		PERFORM objects.bind_to_class(fn, tbl);
	END IF;
END;
$$;

/*
 * class_casts(): the casts from ref to tables of ours, as far as their
 * functions are of the kind adopt() makes, and what there is to repair.
 *
 * Only a function that belongs to the owner of the table, or to the caller,
 * is touched, except to hand one that is exactly as adopt() made it to the
 * owner of its table (which may have changed hands).
 */
CREATE FUNCTION class_casts(OUT fn regprocedure, OUT fnsp name, OUT fname name,
							OUT tbl regclass, OUT nspname name, OUT relname name,
							OUT ours boolean,		-- the function may be changed
							OUT foreign_owner boolean,	-- it is to be handed over
							OUT stale boolean,		-- it names the class as it was called before
							OUT unbound boolean)	-- DROP TABLE would not take it along
	RETURNS SETOF record
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
	SELECT p.oid::regprocedure, pn.nspname, p.proname, c.oid::regclass, n.nspname, c.relname,
		   p.proowner IN (c.relowner, me.oid),
		   p.proowner <> c.relowner AND p.prosrc = want.body
			   AND (me.rolsuper OR (pg_has_role(p.proowner, 'USAGE') AND pg_has_role(c.relowner, 'SET')
									AND has_schema_privilege(c.relowner, pn.oid, 'CREATE'))),
		   p.prosrc <> want.body,
		   NOT EXISTS (SELECT FROM pg_depend d
					   WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid
						 AND d.refclassid = 'pg_class'::regclass AND d.refobjid = c.oid
						 AND d.deptype = 'a')
	FROM pg_cast ca
	JOIN pg_class c ON c.reltype = ca.casttarget AND c.relkind = 'r'
	JOIN pg_namespace n ON n.oid = c.relnamespace
	JOIN pg_proc p ON p.oid = ca.castfunc
	JOIN pg_namespace pn ON pn.oid = p.pronamespace
	JOIN pg_roles me ON me.rolname = current_user
	CROSS JOIN LATERAL (SELECT format('SELECT objects.deref($1, NULL::%I.%I)', n.nspname, c.relname)) want(body)
	WHERE ca.castsource = 'objects.ref'::regtype
	  AND pg_has_role(c.relowner, 'USAGE')
	  AND p.prolang = (SELECT l.oid FROM pg_language l WHERE l.lanname = 'sql')
	  AND p.pronargs = 1 AND p.proargtypes[0] = 'objects.ref'::regtype
	  AND p.proargnames IS NULL AND p.prorettype = c.reltype
	  AND NOT p.prosecdef AND p.proconfig IS NULL
	  AND p.prosrc LIKE 'SELECT objects.deref($1, NULL::%)'
$$;

/*
 * repair_casts(touched): the automatic dependency that lets DROP TABLE take a
 * class's cast along is not something pg_dump knows about, so it is lost in
 * a restore.  Put it back wherever it is missing, and keep the cast function
 * in step with renames and with the owner of the table.
 *
 * Runs after every CREATE TABLE and ALTER TABLE, with the tables the command
 * was about.  Of the others, only the caller's own are repaired beyond what
 * takes no lock: a superuser has the right to all of them, but must not get
 * to wait for, or hear about, whatever their owners do to those functions.
 * Without an argument it repairs all it may.
 */
CREATE FUNCTION repair_casts(touched oid[] DEFAULT NULL) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
	r record;
	repair oid[];
	rename oid[];
	alone boolean := true;
	me oid := (SELECT u.oid FROM pg_roles u WHERE u.rolname = current_user);
BEGIN
	PERFORM objects.require_read_committed();
	SELECT array_agg(k.tbl::oid) FILTER (WHERE k.foreign_owner OR (k.ours AND (k.stale OR k.unbound))),
		   array_agg(k.tbl::oid) FILTER (WHERE k.ours AND (k.fname <> k.relname OR k.fnsp <> k.nspname))
	INTO repair, rename
	FROM objects.class_casts() k JOIN pg_class c ON c.oid = k.tbl
	WHERE touched IS NULL OR c.oid = ANY (touched) OR c.relowner = me
	   OR (k.unbound AND NOT k.stale AND NOT k.foreign_owner AND k.fname = k.relname AND k.fnsp = k.nspname);
	IF repair IS NULL AND rename IS NULL THEN
		RETURN;
	END IF;

	-- Any session's CREATE TABLE or ALTER TABLE gets here, and two of them
	-- repairing the same function at once would fail in PostgreSQL's
	-- catalogs ("tuple concurrently updated").  So one at a time, until the
	-- end of the transaction, and then look again, which now shows what a
	-- session that held the lock before has done.  The key is this
	-- extension's own, but anybody can take it: do not wait for it on
	-- behalf of a command that has nothing to do with it, only do less.
	IF touched IS NULL THEN
		PERFORM pg_advisory_xact_lock('pg_extension'::regclass::oid::int4,
									  hashtext('pg_objects.rebind_casts'));
	ELSE
		alone := pg_try_advisory_xact_lock('pg_extension'::regclass::oid::int4,
										   hashtext('pg_objects.rebind_casts'));
	END IF;
	FOR r IN SELECT * FROM objects.class_casts() k
			 WHERE k.tbl::oid = ANY (repair) AND (alone OR k.tbl::oid = ANY (touched))
			   AND (k.foreign_owner OR (k.ours AND (k.stale OR k.unbound)))
	LOOP
		BEGIN
			IF r.foreign_owner THEN
				PERFORM objects.give_to_owner(r.fn, r.tbl);
				-- its owner until just now could change it until just now
				IF EXISTS (SELECT FROM objects.class_casts() k
						   WHERE k.fn = r.fn AND k.ours AND NOT k.stale) THEN
					r.ours := true;
				ELSE
					RAISE EXCEPTION 'it was changed meanwhile';
				END IF;
			END IF;
			-- The cast function names its class in its body, which a
			-- rename of the table or its schema leaves behind.
			IF r.stale THEN
				EXECUTE format('CREATE OR REPLACE FUNCTION %I.%I(objects.ref) RETURNS %I.%I LANGUAGE sql STABLE PARALLEL SAFE AS %L',
							   r.fnsp, r.fname, r.nspname, r.relname,
							   format('SELECT objects.deref($1, NULL::%I.%I)', r.nspname, r.relname));
			END IF;
			IF r.unbound THEN
				PERFORM objects.bind_to_class(r.fn, r.tbl);
			END IF;
		EXCEPTION WHEN OTHERS THEN
			-- not this command's business: say so and carry on
			RAISE WARNING 'cast function % could not be brought in step with "%": %', r.fn, r.tbl, SQLERRM;
		END;
	END LOOP;

	-- ... and its name, so that the old name is free again.  Best effort:
	-- the cast works whatever its function is called.
	FOR r IN SELECT * FROM objects.class_casts() k
			 WHERE (k.tbl::oid = ANY (repair) OR k.tbl::oid = ANY (rename))
			   AND (alone OR k.tbl::oid = ANY (touched))
			   AND k.ours AND (k.fname <> k.relname OR k.fnsp <> k.nspname)
	LOOP
		BEGIN
			IF r.fnsp <> r.nspname THEN
				EXECUTE format('ALTER FUNCTION %s SET SCHEMA %I', r.fn, r.nspname);
			END IF;
			IF r.fname <> r.relname THEN
				EXECUTE format('ALTER FUNCTION %I.%I(objects.ref) RENAME TO %I', r.nspname, r.fname, r.relname);
			END IF;
		EXCEPTION WHEN OTHERS THEN
			NULL;
		END;
	END LOOP;
END;
$$;

/* rebind_casts(): the same for all classes the caller has the right to. */
CREATE FUNCTION rebind_casts() RETURNS void
LANGUAGE sql
SET search_path = pg_catalog, pg_temp
AS 'SELECT objects.repair_casts()';

/*
 * create_class(tbl, col): turn an inheritance hierarchy rooted at tbl into
 * a class hierarchy by giving every row an identity.
 */
CREATE FUNCTION create_class(tbl regclass, col name DEFAULT 'self') RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
	nsp name;
	rel name;
	seqname name;
	seq regclass;
	t regclass;
	other name;
	coltype oid;
BEGIN
	PERFORM objects.require_read_committed();
	-- every table below is about to be altered: lock them all first, by OID,
	-- so that none can be renamed, dropped or attached underneath the
	-- commands that follow, which name them
	PERFORM objects.lock_table(tbl, true, true);
	SELECT n.nspname, c.relname INTO nsp, rel
	FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
	WHERE c.oid = tbl AND c.relkind = 'r';
	IF NOT FOUND THEN
		RAISE EXCEPTION '"%" is not an ordinary table', tbl;
	END IF;
	FOR t IN SELECT objects.subclasses(tbl) LOOP
		IF objects.self_column(t) IS NOT NULL THEN
			RAISE EXCEPTION '"%" is already a class', t;
		END IF;
		IF (SELECT c.relpersistence FROM pg_class c WHERE c.oid = t) <> 'p' THEN
			RAISE EXCEPTION 'temporary or unlogged table "%" cannot be a class', t
				USING ERRCODE = 'feature_not_supported';
		END IF;
	END LOOP;

	-- Identities start anew below.  Where the hierarchy has been a class
	-- before (ALTER TABLE ... DROP COLUMN self CASCADE), references to its
	-- former objects would come to mean the new ones.
	SELECT a.attrelid::regclass, a.attname INTO t, other
	FROM pg_constraint k
	JOIN pg_attribute a ON a.attrelid = k.conrelid AND a.attnum = k.conkey[1]
	WHERE k.contype = 'c' AND cardinality(k.conkey) = 1 AND a.atttypid = 'objects.ref'::regtype
	  AND objects.constraint_scope(k.oid, a.attnum) IN (SELECT objects.subclasses(tbl))
	LIMIT 1;
	IF FOUND THEN
		RAISE EXCEPTION 'column "%" of "%" may still hold references to objects "%" had when it was a class before', other, t, tbl
			USING ERRCODE = 'object_not_in_prerequisite_state',
				  HINT = 'Set the column to NULL and use objects.unreference() on it first.';
	END IF;

	PERFORM objects.install_event_trigger();

	seqname := objects.fit_name('', rel || '_' || col, '_seq');
	EXECUTE format('CREATE SEQUENCE %I.%I', nsp, seqname);
	seq := format('%I.%I', nsp, seqname)::regclass;

	-- The column may be declared up front (CREATE TABLE person (self objects.ref, ...))
	-- to control its position; otherwise it is appended.
	SELECT a.atttypid INTO coltype FROM pg_attribute a
	WHERE a.attrelid = tbl AND a.attname = col AND NOT a.attisdropped;
	IF NOT FOUND THEN
		EXECUTE format('ALTER TABLE %s ADD COLUMN %I objects.ref', tbl, col);
	ELSIF coltype <> 'objects.ref'::regtype THEN
		RAISE EXCEPTION 'column "%" of "%" exists but is not of type objects.ref', col, tbl;
	END IF;
	FOR t IN SELECT objects.subclasses(tbl) LOOP
		EXECUTE format('UPDATE ONLY %s SET %I = objects.make_ref(%L::regclass, nextval(%L::regclass)) WHERE %I IS NULL',
					   t, col, t, seq, col);
	END LOOP;
	-- created by a superuser or a member of the owning role, it is theirs
	SELECT r.rolname INTO other FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner
	WHERE c.oid = tbl AND r.rolname <> current_user;
	IF FOUND THEN
		EXECUTE format('ALTER SEQUENCE %s OWNER TO %I', seq, other);
	END IF;
	EXECUTE format('ALTER SEQUENCE %s OWNED BY %s.%I', seq, tbl, col);
	EXECUTE format('ALTER TABLE %s ALTER COLUMN %I SET NOT NULL, ADD CONSTRAINT %I CHECK (objects.ref_is_self(%I, tableoid))',
				   tbl, col, objects.fit_name('', rel || '_' || col, '_identity'), col);
	FOR t IN SELECT objects.subclasses(tbl) LOOP
		PERFORM objects.adopt(t);
	END LOOP;
END;
$$;
COMMENT ON FUNCTION create_class(regclass, name) IS
	'make the inheritance hierarchy rooted at the table a class hierarchy: every row gets an identity that is unique across the hierarchy';

------------------------------------------------------------------------
-- Scoped and checked references
------------------------------------------------------------------------

CREATE FUNCTION ri_check() RETURNS trigger
	AS 'MODULE_PATHNAME', 'objects_ri_check' LANGUAGE C;
CREATE FUNCTION ri_recheck() RETURNS trigger
	AS 'MODULE_PATHNAME', 'objects_ri_check' LANGUAGE C;
CREATE FUNCTION ri_guard() RETURNS trigger
	AS 'MODULE_PATHNAME', 'objects_ri_guard' LANGUAGE C;
CREATE FUNCTION ri_dropped(oid, name) RETURNS void
	AS 'MODULE_PATHNAME', 'objects_ri_dropped' LANGUAGE C STRICT;
CREATE FUNCTION lock_hierarchy(regclass) RETURNS void
	AS 'MODULE_PATHNAME', 'objects_lock_hierarchy' LANGUAGE C STRICT;
COMMENT ON FUNCTION lock_hierarchy(regclass) IS
	'lock a class and its subclasses against writes and new subclasses, as adding a foreign key would; requires REFERENCES';
CREATE FUNCTION lock_table(tbl regclass, exclusive boolean, recurse boolean,
						   missing_ok boolean DEFAULT false) RETURNS boolean
	AS 'MODULE_PATHNAME', 'objects_lock_table' LANGUAGE C STRICT;
COMMENT ON FUNCTION lock_table(regclass, boolean, boolean, boolean) IS
	'lock a table (and, with recurse, the tables below it) by its OID, so that it keeps its name and cannot be dropped while commands are built from the name; exclusive takes the owner';
CREATE FUNCTION column_scope(regclass, name) RETURNS regclass
	AS 'MODULE_PATHNAME', 'objects_column_scope_sql' LANGUAGE C STABLE STRICT;
COMMENT ON FUNCTION column_scope(regclass, name) IS 'the class a reference column is scoped to, NULL if unscoped';
CREATE FUNCTION constraint_scope(oid, int2) RETURNS regclass
	AS 'MODULE_PATHNAME', 'objects_constraint_scope' LANGUAGE C STABLE STRICT;
COMMENT ON FUNCTION constraint_scope(oid, int2) IS
	'the class a CHECK constraint scopes the given column to, NULL if it is not a scope constraint';

/*
 * install_guard(tbl): the triggers that watch a class table for the
 * disappearance of referenced objects (DELETE, identity UPDATE, TRUNCATE).
 * The caller must own the table or hold REFERENCES on it or on a class above
 * it; the triggers are created as the table's owner.
 */
CREATE FUNCTION install_guard(tbl regclass) RETURNS void
	AS 'MODULE_PATHNAME', 'objects_install_guard' LANGUAGE C STRICT;

/*
 * check_triggers(tbl, col): the triggers that make column col of tbl a
 * checked reference.  They are recognized by what they do, not by their
 * names, which are derived from the column's name when they are created and
 * do not follow when the column is renamed.
 */
CREATE FUNCTION check_triggers(tbl regclass, col name)
	RETURNS TABLE (tgname name, recheck boolean)
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
BEGIN ATOMIC
	SELECT tg.tgname, false
	FROM pg_attribute a JOIN pg_trigger tg ON tg.tgrelid = a.attrelid
	WHERE a.attrelid = tbl AND a.attname = col AND a.attnum > 0 AND NOT a.attisdropped
	  AND tg.tgfoid = 'objects.ri_check()'::regprocedure AND tg.tgattr[0] = a.attnum
	UNION ALL
	-- fires on any update, WHEN the column changed: the column its WHEN
	-- clause mentions
	SELECT tg.tgname, true
	FROM pg_attribute a JOIN pg_trigger tg ON tg.tgrelid = a.attrelid
	WHERE a.attrelid = tbl AND a.attname = col AND a.attnum > 0 AND NOT a.attisdropped
	  AND tg.tgfoid = 'objects.ri_recheck()'::regprocedure
	  AND (regexp_match(tg.tgqual::text, ':varattno (\d+)'))[1]::int2 = a.attnum;
END;

/*
 * install_check(tbl, col, action, deferrability): the triggers on the
 * referencing side.  The second one catches updates that change the column
 * without naming it.
 */
CREATE FUNCTION free_name(prefix text, body text, suffix text, taken name[]) RETURNS name
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
	candidate name := objects.fit_name(prefix, body, suffix);
	k int := 1;
BEGIN
	-- the usual name may be taken, for one by what was made for a column
	-- that had this name before it was renamed
	WHILE candidate = ANY (taken) LOOP
		k := k + 1;
		candidate := objects.fit_name(prefix, body, '_' || k || suffix);
	END LOOP;
	RETURN candidate;
END;
$$;

/*
 * Validation and key registration read a table's rows with the caller's
 * rights.  Row-level security forced on the owner would hide rows from
 * that, silently: refuse then.
 */
CREATE FUNCTION require_rows_visible(tbl regclass) RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
	IF EXISTS (SELECT FROM objects.subclasses(tbl) AS s(relid) JOIN pg_class c ON c.oid = s.relid
			   WHERE c.relrowsecurity
				 AND (c.relforcerowsecurity OR NOT pg_has_role(c.relowner, 'USAGE')))
	   AND NOT (SELECT r.rolsuper OR r.rolbypassrls FROM pg_roles r WHERE r.rolname = current_user) THEN
		RAISE EXCEPTION 'row-level security would hide rows of "%" or of a table below it from this operation', tbl
			USING ERRCODE = 'feature_not_supported',
				  HINT = 'Run it as a role that bypasses row-level security.';
	END IF;
END;
$$;

CREATE FUNCTION pin_table(tbl regclass) RETURNS boolean
	AS 'MODULE_PATHNAME', 'objects_pin_table' LANGUAGE C STRICT;
COMMENT ON FUNCTION pin_table(regclass) IS
	'lock a table by OID in ACCESS SHARE mode until the end of the transaction';

/* Returns whether it changed anything. */
CREATE FUNCTION install_check(tbl regclass, col name, action text, timing text) RETURNS boolean
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
	has_check boolean;
	has_recheck boolean;
	arank int := CASE action WHEN 'cascade' THEN 2 WHEN 'set null' THEN 1 ELSE 0 END;
	trank int := CASE timing WHEN 'DEFERRABLE INITIALLY DEFERRED' THEN 2
							 WHEN 'DEFERRABLE INITIALLY IMMEDIATE' THEN 1 ELSE 0 END;
	old_arank int;
	old_trank int;
	held int := 0;
	need int;
	r record;
BEGIN
	-- This runs for every ALTER TABLE on a table below a checked one, and
	-- must not lock more than its work takes.  What it reads is acted on,
	-- so it is read under a lock: the weakest one keeps unreference() and
	-- reference() out (held 0); creating triggers takes the lock of CREATE
	-- TRIGGER, which keeps other creators out (1); replacing them takes the
	-- table exclusively (2).  After each stronger lock the state is read
	-- again, by statements that see what was committed during the wait.
	-- (A role without any privilege on the table gets no lock; if there
	-- turns out to be work, the stronger lock refuses it.)
	PERFORM objects.require_read_committed();
	PERFORM objects.pin_table(tbl);
	-- as in reference(), which does not see the children a table gets later
	IF (SELECT c.relpersistence = 't' FROM pg_class c WHERE c.oid = tbl) THEN
		-- other sessions, deleting a referenced object, could not look into it
		RAISE EXCEPTION 'temporary table "%" cannot hold checked references', tbl
			USING ERRCODE = 'feature_not_supported';
	ELSIF (SELECT c.relkind <> 'r' FROM pg_class c WHERE c.oid = tbl) THEN
		RAISE EXCEPTION 'checked references are supported on ordinary tables only, which "%" is not', tbl
			USING ERRCODE = 'feature_not_supported';
	END IF;
	LOOP
		SELECT coalesce(bool_or(NOT ct.recheck), false), coalesce(bool_or(ct.recheck), false),
			   min(CASE split_part(encode(tg.tgargs, 'escape'), '\000', 1)
						WHEN 'cascade' THEN 2 WHEN 'set null' THEN 1 ELSE 0 END)
					FILTER (WHERE NOT ct.recheck),
			   min(CASE WHEN NOT tg.tgdeferrable THEN 0 WHEN tg.tginitdeferred THEN 2 ELSE 1 END)
					FILTER (WHERE NOT ct.recheck)
		INTO has_check, has_recheck, old_arank, old_trank
		FROM objects.check_triggers(tbl, col) ct
		JOIN pg_trigger tg ON tg.tgrelid = tbl AND tg.tgname = ct.tgname;
		-- The column may be checked already, by a declaration of this
		-- table's own or through another parent.  Of two declarations the
		-- stricter setting holds, in each respect on its own, whichever
		-- came first.
		IF has_check AND has_recheck AND old_arank <= arank AND old_trank <= trank THEN
			RETURN false;
		END IF;
		need := CASE WHEN has_check OR has_recheck THEN 2 ELSE 1 END;
		EXIT WHEN held >= need;
		PERFORM objects.lock_table(tbl, need = 2, false);
		held := need;
	END LOOP;
	IF has_check THEN
		arank := least(arank, old_arank);
		trank := least(trank, old_trank);
	END IF;
	FOR r IN SELECT ct.tgname FROM objects.check_triggers(tbl, col) ct LOOP
		EXECUTE format('DROP TRIGGER %I ON %s', r.tgname, tbl);
	END LOOP;
	action := CASE arank WHEN 2 THEN 'cascade' WHEN 1 THEN 'set null' ELSE 'restrict' END;
	timing := CASE trank WHEN 2 THEN 'DEFERRABLE INITIALLY DEFERRED'
						 WHEN 1 THEN 'DEFERRABLE INITIALLY IMMEDIATE' ELSE 'NOT DEFERRABLE' END;
	EXECUTE format('CREATE CONSTRAINT TRIGGER %I AFTER INSERT OR UPDATE OF %I ON %s %s FOR EACH ROW EXECUTE FUNCTION objects.ri_check(%L)',
				   objects.free_name('objects_ref_check_', col, '',
					   ARRAY(SELECT tgname FROM pg_trigger WHERE tgrelid = tbl)),
				   col, tbl, timing, action);
	EXECUTE format('CREATE CONSTRAINT TRIGGER %I AFTER UPDATE ON %s %s FOR EACH ROW WHEN (objects.ref_distinct(OLD.%I, NEW.%I)) EXECUTE FUNCTION objects.ri_recheck(%L)',
				   objects.free_name('objects_ref_recheck_', col, '',
					   ARRAY(SELECT tgname FROM pg_trigger WHERE tgrelid = tbl)),
				   tbl, timing, col, col, action);
	RETURN true;
END;
$$;

/*
 * reference(tbl, col, target, ...): declare that column col of tbl refers to
 * objects of class target (or its subclasses).
 *
 *   scope    - always: a CHECK constraint restricts the column to the class.
 *   checked  - the referenced object must exist, and deleting it applies
 *              on_delete: 'restrict', 'cascade' or 'set null'.
 */
CREATE FUNCTION reference(tbl regclass, col name, target regclass,
						  on_delete text DEFAULT 'restrict',
						  checked boolean DEFAULT true,
						  "deferrable" boolean DEFAULT false,
						  index boolean DEFAULT true) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
	attno int2;
	coltype oid;
	rel name;
	action text := lower(on_delete);
	t regclass;
	bad objects.ref;
	scope_name name;
	stale name;
	eff_action text;
	eff_deferrable boolean;
BEGIN
	PERFORM objects.require_read_committed();
	IF action NOT IN ('restrict', 'cascade', 'set null') THEN
		RAISE EXCEPTION 'on_delete must be one of: restrict, cascade, set null';
	END IF;
	IF checked THEN
		-- As when adding a foreign key: nobody may write to the referenced
		-- tables, add subclasses to them, or write to the referencing ones
		-- until this is committed, so that the validation below cannot be
		-- overtaken.  Also checks the REFERENCES privilege on the target.
		-- The referenced side first, as a delete locks them in that order.
		PERFORM objects.lock_hierarchy(target);
	ELSE
		-- so that it cannot be dropped (without CASCADE, the new scope's
		-- dependency on it being invisible to others) before this commits
		PERFORM objects.pin_table(target);
	END IF;
	-- By OID, before anything about the tables is looked up: the commands
	-- below name them, and the facts tested here must still hold then.
	PERFORM objects.lock_table(tbl, true, true);
	SELECT a.attnum, a.atttypid INTO attno, coltype FROM pg_attribute a
	WHERE a.attrelid = tbl AND a.attname = col AND NOT a.attisdropped;
	IF NOT FOUND THEN
		RAISE EXCEPTION 'column "%" of "%" does not exist', col, tbl;
	ELSIF coltype <> 'objects.ref'::regtype THEN
		RAISE EXCEPTION 'column "%" of "%" is not of type objects.ref', col, tbl;
	END IF;
	IF objects.self_column(target) IS NULL THEN
		RAISE EXCEPTION '"%" is not a class', target
			USING HINT = 'Use objects.create_class() first.';
	END IF;
	IF checked AND EXISTS (SELECT FROM objects.subclasses(tbl) AS s(relid) JOIN pg_class c ON c.oid = s.relid
						   WHERE c.relpersistence = 't') THEN
		-- other sessions, deleting a referenced object, could not look into it
		RAISE EXCEPTION 'a temporary table cannot hold checked references'
			USING ERRCODE = 'feature_not_supported';
	END IF;
	IF EXISTS (SELECT FROM objects.subclasses(tbl) AS s(relid) JOIN pg_class c ON c.oid = s.relid
			   WHERE c.relkind <> 'r') THEN
		RAISE EXCEPTION 'checked and scoped references are supported on ordinary tables only, which "%" or one of its children is not', tbl
			USING ERRCODE = 'feature_not_supported';
	END IF;
	SELECT c.relname INTO rel FROM pg_class c WHERE c.oid = tbl;

	-- One declaration per column and table: a second one would add a second
	-- scope and leave the action as it was.
	IF EXISTS (SELECT FROM pg_constraint k
			   WHERE k.conrelid = tbl AND k.contype = 'c' AND k.conislocal AND k.coninhcount = 0
				 AND k.conkey = ARRAY[attno]
				 AND objects.constraint_scope(k.oid, attno) IS NOT NULL) THEN
		RAISE EXCEPTION 'column "%" of "%" is declared a reference already', col, tbl
			USING ERRCODE = 'duplicate_object',
				  HINT = 'Use objects.unreference() first.';
	END IF;
	-- Checks left behind where the scope was dropped by hand (ALTER TABLE ...
	-- DROP CONSTRAINT instead of unreference()) still refuse dangling
	-- references, and would go on under the new scope with the old action.
	FOR t, stale IN
		SELECT s.relid, ct.tgname
		FROM objects.subclasses(tbl) AS s(relid), objects.check_triggers(s.relid, col) ct
		WHERE objects.column_scope(s.relid, col) IS NULL
	LOOP
		EXECUTE format('DROP TRIGGER %I ON %s', stale, t);
	END LOOP;
	-- anywhere in the hierarchy the constraint is inherited into
	scope_name := objects.free_name('', rel || '_' || col, '_scope',
		ARRAY(SELECT k.conname FROM objects.subclasses(tbl) s
			  JOIN pg_constraint k ON k.conrelid = s::oid));
	-- the target by OID: unchecked, it is not locked and could be renamed
	EXECUTE format('ALTER TABLE %s ADD CONSTRAINT %I CHECK (objects.is_of(%I, %L::regclass))',
				   tbl, scope_name, col, target::oid);

	IF checked THEN
		FOR t IN SELECT objects.subclasses(target) LOOP
			PERFORM objects.install_guard(t);
		END LOOP;
		FOR t IN SELECT objects.subclasses(tbl) LOOP
			PERFORM objects.install_check(t, col, action,
				CASE WHEN "deferrable" THEN 'DEFERRABLE INITIALLY IMMEDIATE' ELSE 'NOT DEFERRABLE' END);
		END LOOP;
		-- the column may be checked through another parent, more strictly
		SELECT split_part(encode(tg.tgargs, 'escape'), '\000', 1), tg.tgdeferrable
		INTO eff_action, eff_deferrable
		FROM objects.check_triggers(tbl, col) ct
		JOIN pg_trigger tg ON tg.tgrelid = tbl AND tg.tgname = ct.tgname
		WHERE NOT ct.recheck;
		IF eff_action <> action OR eff_deferrable <> "deferrable" THEN
			RAISE NOTICE 'column "%" of "%" is checked more strictly through another declaration: on delete %, %',
				col, tbl, eff_action,
				CASE WHEN eff_deferrable THEN 'deferrable' ELSE 'not deferrable' END;
		END IF;
		PERFORM objects.require_rows_visible(tbl);
		EXECUTE format('SELECT %I FROM %s WHERE %I IS NOT NULL AND NOT objects.ref_exists(%I) LIMIT 1',
					   col, tbl, col, col) INTO bad;
		IF bad IS NOT NULL THEN
			RAISE EXCEPTION 'column "%" of "%" contains a dangling reference: %', col, tbl, bad
				USING ERRCODE = 'foreign_key_violation';
		END IF;
	END IF;

	IF index THEN
		FOR t IN SELECT objects.subclasses(tbl) LOOP
			IF NOT EXISTS (SELECT FROM pg_index i
						   WHERE i.indrelid = t AND i.indisvalid AND i.indpred IS NULL
							 AND i.indkey[0] = (SELECT a.attnum FROM pg_attribute a
												WHERE a.attrelid = t AND a.attname = col)) THEN
				EXECUTE format('CREATE INDEX ON %s (%I)', t, col);
			END IF;
		END LOOP;
	END IF;
END;
$$;
COMMENT ON FUNCTION reference(regclass, name, regclass, text, boolean, boolean, boolean) IS
	'scope a reference column to a class and, if checked, enforce that its targets exist (a foreign key into an inheritance hierarchy)';

CREATE FUNCTION unreference(tbl regclass, col name) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
SET client_min_messages = warning
AS $$
DECLARE
	t regclass;
	con name;
	before text;
BEGIN
	PERFORM objects.require_read_committed();
	-- By OID, before anything is looked up or named: a table renamed or
	-- dropped by another session in between must not be missed.
	PERFORM objects.lock_table(tbl, true, true);
	IF NOT EXISTS (SELECT FROM pg_attribute a WHERE a.attrelid = tbl AND a.attname = col
				   AND a.attnum > 0 AND NOT a.attisdropped) THEN
		RAISE EXCEPTION 'column "%" of "%" does not exist', col, tbl
			USING ERRCODE = 'undefined_column';
	END IF;
	-- A column inherited from a table where it is checked is checked here
	-- too, or the parent's guarantee would not hold for this table's rows.
	SELECT i.inhparent::regclass INTO t
	FROM pg_inherits i
	JOIN pg_trigger tg ON tg.tgrelid = i.inhparent AND tg.tgfoid = 'objects.ri_check()'::regprocedure
	JOIN pg_attribute a ON a.attrelid = tg.tgrelid AND a.attnum = tg.tgattr[0] AND a.attname = col
	WHERE i.inhrelid = tbl
	LIMIT 1;
	IF FOUND THEN
		RAISE EXCEPTION 'column "%" of "%" is a checked reference inherited from "%"', col, tbl, t
			USING ERRCODE = 'feature_not_supported',
				  HINT = 'Use unreference() on that table. A scope this table adds of its own is dropped with ALTER TABLE ... DROP CONSTRAINT.';
	END IF;
	-- Triggers are looked up by table OID and by what they do (their names
	-- do not follow a renamed column) and dropped without IF EXISTS, so that
	-- nothing can be skipped silently.
	FOR t, con IN
		SELECT s, ct.tgname
		FROM objects.subclasses(tbl) s, objects.check_triggers(s, col) ct
	LOOP
		EXECUTE format('DROP TRIGGER %I ON %s', con, t);
	END LOOP;
	-- A table below this one may inherit the column along another line as
	-- well, from a table outside where it is checked: it, and the tables
	-- below it, stay checked, now on that declaration's terms.
	-- (subclasses() lists a table after one of its parents, not after all
	-- of them: repeat until a pass neither adds a check nor tightens one.
	-- Each change makes a table stricter, so this ends.)
	LOOP
		SELECT string_agg(format('%s %s %s %s', tg.tgrelid, encode(tg.tgargs, 'hex'),
								 tg.tgdeferrable, tg.tginitdeferred), ',' ORDER BY tg.tgrelid, tg.tgattr[0])
		INTO before FROM objects.subclasses(tbl) s
		JOIN pg_trigger tg ON tg.tgrelid = s::oid AND tg.tgfoid = 'objects.ri_check()'::regprocedure;
		FOR t IN SELECT s FROM objects.subclasses(tbl) s WHERE s <> tbl LOOP
			PERFORM objects.inherit_triggers_from_parents(t, false);
		END LOOP;
		EXIT WHEN before IS NOT DISTINCT FROM
			(SELECT string_agg(format('%s %s %s %s', tg.tgrelid, encode(tg.tgargs, 'hex'),
									  tg.tgdeferrable, tg.tginitdeferred), ',' ORDER BY tg.tgrelid, tg.tgattr[0])
			 FROM objects.subclasses(tbl) s
			 JOIN pg_trigger tg ON tg.tgrelid = s::oid AND tg.tgfoid = 'objects.ri_check()'::regprocedure);
	END LOOP;
	con := NULL;
	SELECT c.conname INTO con FROM pg_constraint c JOIN pg_attribute a
		ON a.attrelid = c.conrelid AND a.attname = col
	WHERE c.conrelid = tbl AND c.contype = 'c' AND c.conkey = ARRAY[a.attnum]
	  AND c.conislocal AND c.coninhcount = 0
	  AND objects.constraint_scope(c.oid, a.attnum) IS NOT NULL
	ORDER BY c.conname LIMIT 1;
	IF con IS NOT NULL THEN
		EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', tbl, con);
	END IF;
END;
$$;

/*
 * inherit_triggers(tbl): triggers are not inherited, so copy our integrity
 * triggers from the parents of a new child table.  Idempotent.
 */
CREATE FUNCTION inherit_triggers(tbl regclass) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
	t regclass;
	before oid[] := ARRAY(SELECT tg.oid FROM pg_trigger tg WHERE tg.tgrelid = tbl ORDER BY tg.oid);
BEGIN
	PERFORM objects.require_read_committed();
	PERFORM objects.inherit_triggers_from_parents(tbl);
	-- A table that joins a hierarchy (ALTER TABLE ... INHERIT) may have
	-- children of its own, which come under the same checks and keys.
	-- subclasses() lists a table after at least one of its parents.  A
	-- session that is just adding a child further down has seen nothing of
	-- this and left it without: wait for it, and keep others out.
	IF before IS DISTINCT FROM ARRAY(SELECT tg.oid FROM pg_trigger tg WHERE tg.tgrelid = tbl ORDER BY tg.oid)
	   AND EXISTS (SELECT FROM pg_inherits i WHERE i.inhparent = tbl) THEN
		PERFORM objects.lock_table(tbl, false, true);
	END IF;
	FOR t IN SELECT s FROM objects.subclasses(tbl) s WHERE s <> tbl LOOP
		PERFORM objects.inherit_triggers_from_parents(t);
	END LOOP;
END;
$$;

CREATE FUNCTION inherit_triggers_from_parents(tbl regclass, fresh boolean DEFAULT true) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
	r record;
	bad objects.ref;
	scope regclass;
	was_checked boolean;
	has_rows boolean;
	trg name;
BEGIN
	FOR r IN
		-- One row per checked column (and one for the guard).  Parents that
		-- disagree: the stricter setting wins, in each respect on its own.
		SELECT p.proname, a.attname AS col,
			   CASE min(CASE split_part(encode(tg.tgargs, 'escape'), '\000', 1)
							 WHEN 'cascade' THEN 2 WHEN 'set null' THEN 1 ELSE 0 END)
					WHEN 2 THEN 'cascade' WHEN 1 THEN 'set null' ELSE 'restrict' END AS action,
			   bool_and(tg.tgdeferrable) AS tgdeferrable,
			   bool_and(tg.tginitdeferred) AS tginitdeferred
		FROM pg_inherits i
		JOIN pg_trigger tg ON tg.tgrelid = i.inhparent AND NOT tg.tgisinternal
		JOIN pg_proc p ON p.oid = tg.tgfoid
		LEFT JOIN pg_attribute a ON p.proname = 'ri_check'
			AND a.attrelid = tg.tgrelid AND a.attnum = tg.tgattr[0]
		WHERE i.inhrelid = tbl
		  AND p.pronamespace = 'objects'::regnamespace AND p.proname IN ('ri_check', 'ri_guard')
		  -- Not checks that outlived their scope (dropped by hand, or with
		  -- the class it named): they are nobody's declaration any more.
		  AND (p.proname <> 'ri_check' OR objects.column_scope(tg.tgrelid, a.attname) IS NOT NULL)
		GROUP BY p.proname, a.attname
		ORDER BY p.proname, a.attname
	LOOP
		IF r.proname = 'ri_guard' THEN
			IF objects.self_column(tbl) IS NOT NULL THEN
				PERFORM objects.install_guard(tbl);
			END IF;
		ELSE
			was_checked := EXISTS (SELECT FROM objects.check_triggers(tbl, r.col) ct WHERE NOT ct.recheck);
			IF objects.install_check(tbl, r.col, r.action,
					CASE WHEN r.tgdeferrable THEN
						 CASE WHEN r.tginitdeferred THEN 'DEFERRABLE INITIALLY DEFERRED'
							  ELSE 'DEFERRABLE INITIALLY IMMEDIATE' END
						 ELSE 'NOT DEFERRABLE' END)
			   AND fresh AND NOT was_checked THEN
				-- A table that holds checked references from now on (a new
				-- child, or one joining with ALTER TABLE ... INHERIT; not one
				-- that unreference() leaves checked along another line).
				--
				-- As in reference(): until this commits, and everybody has
				-- been told, nothing may be deleted from the referenced
				-- tables.  A delete under way knows nothing of this table
				-- yet; one that starts later waits here and then learns of
				-- it.  Not only for rows the table has now: those put in by
				-- this same transaction become visible, and the locks they
				-- hold on their targets end, a moment before other sessions
				-- hear of the new trigger.  Takes REFERENCES.
				scope := objects.column_scope(tbl, r.col);
				IF scope IS NOT NULL THEN
					PERFORM objects.lock_hierarchy(scope);
				END IF;
				-- Rows the table brings along must satisfy the check like
				-- new ones; all of them must be seen for that.
				PERFORM objects.require_rows_visible(tbl);
				EXECUTE format('SELECT %I FROM ONLY %s WHERE %I IS NOT NULL AND NOT objects.ref_exists(%I) LIMIT 1',
							   r.col, tbl, r.col, r.col) INTO bad;
				IF bad IS NOT NULL THEN
					RAISE EXCEPTION 'column "%" of "%" contains a dangling reference: %', r.col, tbl, bad
						USING ERRCODE = 'foreign_key_violation';
				END IF;
			END IF;
		END IF;
	END LOOP;

	-- Hierarchy keys: the row trigger, the truncate trigger, and the keys of
	-- any rows the table already holds (ALTER TABLE ... INHERIT).  A key is
	-- known by the parent's trigger, under the name create_key() gave it
	-- and with a function of the kind create_key() makes, and the registry
	-- must be the one create_key() made for it.
	FOR r IN
		SELECT DISTINCT ON (tg.tgfoid, (tg.tgtype & 32)) tg.tgfoid::regprocedure AS fn,
			   (tg.tgtype & 32) <> 0 AS is_truncate,
			   rc.oid::regclass AS reg, rc.relname AS regname, rc.relowner AS regowner
		FROM pg_inherits i
		JOIN pg_trigger tg ON tg.tgrelid = i.inhparent AND NOT tg.tgisinternal
			AND tg.tgname LIKE 'objects\_hkey%'
		JOIN pg_proc p ON p.oid = tg.tgfoid AND p.proname LIKE '%\_hkey\_sync' AND p.prosecdef
			AND p.pronargs = 0 AND p.prorettype = 'trigger'::regtype
		LEFT JOIN pg_class rc ON rc.relnamespace = p.pronamespace AND rc.relkind = 'r'
			AND rc.relname = regexp_replace(p.proname, '_sync$', '') AND rc.relowner = p.proowner
			AND EXISTS (SELECT FROM pg_description d
						WHERE d.classoid = 'pg_class'::regclass AND d.objoid = rc.oid AND d.objsubid = 0
						  AND d.description LIKE 'pg\_objects key registry:%')
			AND EXISTS (SELECT FROM pg_attribute a
						WHERE a.attrelid = rc.oid AND a.attname = 'holder'
						  AND a.atttypid = 'regclass'::regtype AND NOT a.attisdropped)
		WHERE i.inhrelid = tbl
		  AND NOT EXISTS (SELECT FROM pg_trigger own
						  WHERE own.tgrelid = tbl AND own.tgfoid = tg.tgfoid
							AND (own.tgtype & 32) = (tg.tgtype & 32))
		ORDER BY tg.tgfoid, (tg.tgtype & 32)
	LOOP
		IF r.reg IS NULL THEN
			RAISE EXCEPTION 'the key registry that trigger function % feeds is missing', r.fn
				USING ERRCODE = 'object_not_in_prerequisite_state',
					  HINT = 'The registry is the table named like the function without "_sync", in its schema, with its owner and with the comment create_key() gave it. If the key is to go instead, drop the function with CASCADE.';
		END IF;
		IF (SELECT c.relkind <> 'r' OR c.relpersistence <> 'p' FROM pg_class c WHERE c.oid = tbl) THEN
			-- see create_key()
			RAISE EXCEPTION 'table "%" is not an ordinary permanent table and cannot come under hierarchy key "%"', tbl, r.regname
				USING ERRCODE = 'feature_not_supported';
		END IF;
		-- by OID, so that the name is the table's when the trigger is created
		PERFORM objects.lock_table(tbl, false, false);
		trg := CASE WHEN r.is_truncate THEN 'objects_hkeyt_' ELSE 'objects_hkey_' END || r.regname;
		IF EXISTS (SELECT FROM pg_trigger own WHERE own.tgrelid = tbl AND own.tgname = trg) THEN
			-- e.g. below two hierarchies whose keys are named alike; a table
			-- silently outside one of them would be worse
			RAISE EXCEPTION 'trigger "%" of "%" is in the way of hierarchy key "%"', trg, tbl, r.reg
				USING ERRCODE = 'duplicate_object';
		END IF;
		IF r.is_truncate THEN
			EXECUTE format('CREATE TRIGGER %I AFTER TRUNCATE ON %s FOR EACH STATEMENT EXECUTE FUNCTION %s',
						   trg, tbl, r.fn);
		ELSE
			EXECUTE format('CREATE TRIGGER %I AFTER INSERT OR DELETE OR UPDATE ON %s FOR EACH ROW EXECUTE FUNCTION %s',
						   trg, tbl, r.fn);
			-- The registry's triggers and rules are its owner's code and
			-- must not run with the rights of whoever alters the table:
			-- register_holder() writes it as that owner, which it can where
			-- the owner is the table's too.  It forgets what the table may
			-- have left behind while it had lost its trigger, and enters
			-- the keys of the rows it holds.
			IF r.regowner = (SELECT c.relowner FROM pg_class c WHERE c.oid = tbl) THEN
				PERFORM objects.register_holder(r.reg, tbl);
			ELSE
				-- A table of another owner can come under the key with its
				-- trigger alone: while it is empty.
				PERFORM objects.require_rows_visible(tbl);
				EXECUTE format('SELECT EXISTS (SELECT FROM ONLY %s)', tbl) INTO has_rows;
				IF has_rows THEN
					RAISE EXCEPTION 'table "%" has rows and cannot come under hierarchy key "%", which has another owner', tbl, r.regname
						USING ERRCODE = 'feature_not_supported',
							  HINT = 'Attach the table empty and insert its rows afterwards, or give table and key the same owner.';
				END IF;
			END IF;
		END IF;
	END LOOP;
END;
$$;

CREATE VIEW classes AS
	SELECT c.oid::regclass AS class,
		   objects.self_column(c.oid) AS identity_column,
		   ARRAY(SELECT i.inhparent::regclass FROM pg_catalog.pg_inherits i
				 WHERE i.inhrelid = c.oid ORDER BY i.inhseqno) AS superclasses
	FROM pg_catalog.pg_class c
	WHERE c.relkind = 'r' AND c.relchecks > 0
	  AND pg_catalog.has_table_privilege(c.oid, 'SELECT')
	  AND objects.self_column(c.oid) IS NOT NULL;
COMMENT ON VIEW classes IS 'all class tables';

CREATE VIEW reference_columns AS
	SELECT a.attrelid::regclass AS "table",
		   a.attname AS "column",
		   objects.column_scope(a.attrelid, a.attname) AS scope,
		   tg.oid IS NOT NULL AS checked,
		   CASE WHEN tg.oid IS NOT NULL
				THEN split_part(encode(tg.tgargs, 'escape'), '\000', 1) END AS on_delete
	FROM pg_catalog.pg_attribute a
	JOIN pg_catalog.pg_class c ON c.oid = a.attrelid AND c.relkind = 'r'
	LEFT JOIN pg_catalog.pg_trigger tg ON tg.tgrelid = a.attrelid
		AND tg.tgfoid = 'objects.ri_check()'::regprocedure AND tg.tgattr[0] = a.attnum
	WHERE a.atttypid = 'objects.ref'::regtype AND a.attnum > 0 AND NOT a.attisdropped
	  AND c.relnamespace <> 'objects'::regnamespace
	  AND a.attname IS DISTINCT FROM objects.self_column(a.attrelid);
COMMENT ON VIEW reference_columns IS 'all reference columns with their scope and integrity settings';

------------------------------------------------------------------------
-- Hierarchy-wide keys
--
-- A UNIQUE constraint on an inheritance parent covers only the parent's
-- own rows, and a FOREIGN KEY to the parent cannot see rows of its
-- children.  A hierarchy key fixes both for arbitrary user columns by
-- maintaining a key registry: one ordinary table holding every key of the
-- whole hierarchy under a real PRIMARY KEY.  Uniqueness is then enforced by
-- a real unique index (so it is correct under any concurrency), and other
-- tables can point real foreign keys at the registry.
------------------------------------------------------------------------

CREATE FUNCTION key_registry_name(tbl regclass, cols name[]) RETURNS name
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
RETURN (SELECT objects.fit_name('', c.relname || '_' || array_to_string(cols, '_'), '_hkey', 49)
		FROM pg_class c WHERE c.oid = tbl);

/*
 * table_keys(tbl): the hierarchy keys a table is under, known by its triggers
 * under the name create_key() gave them and with a function of the kind it
 * makes; the registry is the table named like the function without "_sync".
 */
CREATE FUNCTION table_keys(tbl regclass, OUT fn oid, OUT registry regclass, OUT cols name[])
	RETURNS SETOF record
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
	SELECT DISTINCT ON (p.oid) p.oid, rc.oid::regclass,
		   ARRAY(SELECT a.attname FROM pg_attribute a
				 WHERE a.attrelid = rc.oid AND a.attnum > 0 AND NOT a.attisdropped
				   AND a.attname <> 'holder'
				 ORDER BY a.attnum)
	FROM pg_trigger tg
	JOIN pg_proc p ON p.oid = tg.tgfoid AND p.proname LIKE '%\_hkey\_sync' AND p.prosecdef
		AND p.pronargs = 0 AND p.prorettype = 'trigger'::regtype
	JOIN pg_class rc ON rc.relnamespace = p.pronamespace AND rc.relkind = 'r'
		AND rc.relname = regexp_replace(p.proname, '_sync$', '')
	JOIN pg_description d ON d.classoid = 'pg_class'::regclass AND d.objoid = rc.oid AND d.objsubid = 0
		AND d.description LIKE 'pg\_objects key registry:%'
	WHERE tg.tgrelid = tbl AND NOT tg.tgisinternal AND tg.tgname LIKE 'objects\_hkey%'
	ORDER BY p.oid
$$;

-- By what feeds it, as neither the registry's name nor its schema follow when
-- the table is renamed or moved; by name if the table has lost its triggers.
CREATE FUNCTION key_registry(tbl regclass, VARIADIC cols name[]) RETURNS regclass
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
RETURN coalesce(
	(SELECT k.registry FROM objects.table_keys(tbl) k
	 WHERE k.cols = $2
	   -- the hierarchy's key, not one that the table is merely under
	   AND NOT EXISTS (SELECT FROM pg_inherits i JOIN pg_trigger tg ON tg.tgrelid = i.inhparent
					   WHERE i.inhrelid = tbl AND tg.tgfoid = k.fn)
	 ORDER BY k.registry::oid LIMIT 1),
	(SELECT r.oid::regclass
	 FROM pg_class c JOIN pg_class r ON r.relnamespace = c.relnamespace
		 AND r.relname = objects.key_registry_name(tbl, cols)
	 WHERE c.oid = tbl
	   -- the name alone is ambiguous: (x, y) and (x_y) share it
	   AND ARRAY(SELECT a.attname FROM pg_attribute a
				 WHERE a.attrelid = r.oid AND a.attnum > 0 AND NOT a.attisdropped
				   AND a.attname <> 'holder'
				 ORDER BY a.attnum) = cols));
COMMENT ON FUNCTION key_registry(regclass, name[]) IS
	'the registry table of a hierarchy key: the table to point foreign keys at';

/*
 * cleanup_keys(registries): a key registry and its sync function are ordinary
 * objects of their own, so dropping the hierarchy leaves them behind (the
 * triggers go with the tables).  Remove registries that no trigger feeds any
 * more, unless something still depends on them or they hold keys of tables
 * that exist.  After a DROP TABLE this runs for the registries the dropped
 * tables fed, and only for them: every session's drops get here, and a
 * registry they have nothing to do with must neither be touched (it may be
 * half restored) nor make them wait or fail.  Without an argument, by hand:
 * all registries the caller could drop.
 */
CREATE FUNCTION cleanup_keys(registries oid[] DEFAULT NULL) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
SET client_min_messages = warning
AS $$
DECLARE
	r record;
	live boolean;
BEGIN
	PERFORM objects.require_read_committed();
	FOR r IN
		-- dropping one registry fires the drop trigger, and with it this
		-- function, again
		SELECT c.oid AS regid, p.oid AS fnid
		FROM pg_class c
		JOIN pg_namespace n ON n.oid = c.relnamespace
		JOIN pg_description d ON d.classoid = 'pg_class'::regclass AND d.objoid = c.oid AND d.objsubid = 0
			AND d.description LIKE 'pg\_objects key registry:%'
		JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = 'holder'
			AND a.atttypid = 'regclass'::regtype AND NOT a.attisdropped
		JOIN pg_proc p ON p.pronamespace = c.relnamespace AND p.proname = c.relname || '_sync'
			AND p.pronargs = 0 AND p.proowner = c.relowner AND p.prosecdef
			AND p.prorettype = 'trigger'::regtype
		WHERE c.relkind = 'r'
		  AND (registries IS NULL OR c.oid = ANY (registries))
		  AND pg_has_role(c.relowner, 'USAGE')
		  AND NOT EXISTS (SELECT FROM pg_trigger t WHERE t.tgfoid = p.oid)
		  -- still referenced by a foreign key: leave it to the user
		  AND NOT EXISTS (SELECT FROM pg_constraint k WHERE k.confrelid = c.oid)
		-- one order for all sessions, which lock them
		ORDER BY c.oid
	LOOP
		-- by OID: a registry that is gone by now is skipped, and one that
		-- has been renamed is still the one that is dropped
		IF NOT objects.lock_table(r.regid, true, false, true) THEN
			CONTINUE;
		END IF;
		-- Nor one that, while we waited for the lock, got a foreign key
		-- pointing at it or a trigger feeding it.  A statement of its own:
		-- it must see what was committed during the wait.
		IF EXISTS (SELECT FROM pg_trigger t WHERE t.tgfoid = r.fnid)
		   OR EXISTS (SELECT FROM pg_constraint k WHERE k.confrelid = r.regid) THEN
			CONTINUE;
		END IF;
		BEGIN
			-- keys of tables that exist: not left over from a dropped
			-- hierarchy, whatever else it is (a restore under way, a table
			-- that lost its trigger)
			EXECUTE format('SELECT EXISTS (SELECT FROM %s k JOIN pg_catalog.pg_class h ON h.oid = k.holder)',
						   r.regid::regclass) INTO live;
			IF NOT live THEN
				IF EXISTS (SELECT FROM pg_proc WHERE oid = r.fnid) THEN
					EXECUTE format('DROP FUNCTION %s', r.fnid::regprocedure);
				END IF;
				EXECUTE format('DROP TABLE %s', r.regid::regclass);
			END IF;
		EXCEPTION WHEN dependent_objects_still_exist OR insufficient_privilege THEN
			-- a view on it, say: the user's to remove; not a reason for
			-- the DROP TABLE that led here to fail
			NULL;
		END;
	END LOOP;
END;
$$;

CREATE FUNCTION holds_rows(tbl regclass) RETURNS boolean
	AS 'MODULE_PATHNAME', 'objects_holds_rows' LANGUAGE C VOLATILE STRICT;
COMMENT ON FUNCTION holds_rows(regclass) IS
	'for triggers: does this very table, without its children, have any row?';

/*
 * key_function_body(registry): the body of the trigger function that feeds a
 * key registry.  The registry's columns are the key's, by name and order.
 */
CREATE FUNCTION key_function_body(registry regclass) RETURNS text
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
	reg text;
	base name;
	ncols int;
	collist text;
	newlist text;
	oldlist text;
	match_old text;
	match_new text;
	changed text;
	set_new text;
	missing text;
BEGIN
	SELECT format('%I.%I', n.nspname, c.relname), c.relname INTO STRICT reg, base
	FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
	WHERE c.oid = registry;
	SELECT count(*),
		   string_agg(format('%I', a.attname), ', ' ORDER BY a.attnum),
		   string_agg(format('NEW.%I', a.attname), ', ' ORDER BY a.attnum),
		   string_agg(format('OLD.%I', a.attname), ', ' ORDER BY a.attnum),
		   string_agg(format('%I = NEW.%I', a.attname, a.attname), ', ' ORDER BY a.attnum)
	INTO ncols, collist, newlist, oldlist, set_new
	FROM pg_attribute a
	WHERE a.attrelid = registry AND a.attnum > 0 AND NOT a.attisdropped AND a.attname <> 'holder';

	-- Compare keys with the very operators the registry's primary key uses,
	-- schema-qualified: "=" for a type such as objects.ref or citext is not
	-- on the function's search path.
	SELECT string_agg(format('k.%1$I OPERATOR(%2$I.%3$s) OLD.%1$I',
							 a.attname, opn.nspname, op.oprname), ' AND ' ORDER BY k.ord),
		   string_agg(format('k.%1$I OPERATOR(%2$I.%3$s) NEW.%1$I',
							 a.attname, opn.nspname, op.oprname), ' AND ' ORDER BY k.ord),
		   string_agg(format('((NEW.%1$I IS NULL) <> (OLD.%1$I IS NULL) OR NOT (NEW.%1$I OPERATOR(%2$I.%3$s) OLD.%1$I))',
							 a.attname, opn.nspname, op.oprname), ' OR ' ORDER BY k.ord)
	INTO match_old, match_new, changed
	FROM pg_index i
	CROSS JOIN LATERAL unnest(i.indkey::int2[], i.indclass::oid[]) WITH ORDINALITY AS k(attnum, opc, ord)
	JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum
	JOIN pg_opclass oc ON oc.oid = k.opc
	JOIN pg_amop ao ON ao.amopfamily = oc.opcfamily AND ao.amopmethod = oc.opcmethod
		AND ao.amoplefttype = oc.opcintype AND ao.amoprighttype = oc.opcintype AND ao.amopstrategy = 3
	JOIN pg_operator op ON op.oid = ao.amopopr
	JOIN pg_namespace opn ON opn.oid = op.oprnamespace
	WHERE i.indrelid = registry AND i.indisprimary
	HAVING count(*) = ncols;
	IF match_old IS NULL THEN
		RAISE EXCEPTION 'cannot find the equality operators for the key columns of "%"', registry;
	END IF;

	missing := format($f$RAISE EXCEPTION 'the key of the row is not in "%%"', %1$L
		USING ERRCODE = CASE WHEN pg_catalog.current_setting('transaction_isolation') IN ('repeatable read', 'serializable')
							 THEN 'serialization_failure' ELSE 'triggered_data_change_violation' END,
			  DETAIL = 'Another trigger or a function in RETURNING has changed or deleted the row again before its key was entered, or the row was written while this trigger was disabled, or its key after this transaction took its snapshot.',
			  HINT = pg_catalog.format('Change keys, or the existence of the row, in a BEFORE trigger, or in an AFTER trigger whose name sorts after %%I. If the registry has fallen behind, run objects.register_holder() for it and this table. In a REPEATABLE READ or SERIALIZABLE transaction, retry.', TG_NAME);$f$,
		base);

	-- The body as a literal of its own: written between dollar quotes here, a
	-- column, table or schema name containing the quote's tag would end it
	-- and have the rest run as statements.
	RETURN format($f$
		BEGIN
			-- A transaction whose snapshot predates this key cannot see the
			-- registry's rows and would silently fail to maintain them.  One
			-- whose snapshot predates this table, or its joining the keyed
			-- hierarchy, cannot see the table in the catalogs, and the test
			-- below for keys of dropped tables would take its keys for such.
			-- Either way the snapshot does not show this very trigger.
			IF pg_catalog.current_setting('transaction_isolation') IN ('repeatable read', 'serializable') THEN
				IF NOT EXISTS (SELECT FROM pg_catalog.pg_class c
							   WHERE c.oid = %9$L::pg_catalog.regclass) THEN
					RAISE EXCEPTION 'hierarchy key "%%" was created after this transaction took its snapshot', %10$L
						USING ERRCODE = 'serialization_failure', HINT = 'Retry the transaction.';
				END IF;
				IF NOT EXISTS (SELECT FROM pg_catalog.pg_trigger t
							   WHERE t.tgrelid = TG_RELID AND t.tgname = TG_NAME) THEN
					RAISE EXCEPTION 'table "%%" came under hierarchy key "%%" after this transaction took its snapshot',
						TG_TABLE_NAME, %10$L
						USING ERRCODE = 'serialization_failure', HINT = 'Retry the transaction.';
				END IF;
			END IF;
			-- Each event below takes exactly one key out, or puts exactly
			-- one in, or fails.  So whatever the order in which the events
			-- of a statement get here, what is left in the end is what was
			-- there plus what was written minus what was removed: the keys
			-- of the rows.  A key that should be taken out and is not there
			-- must therefore never be passed over.  It is missing when an
			-- AFTER trigger that fired before this one, or a function in
			-- RETURNING, changed a row again whose first change has not been
			-- here yet; its key would come in later and stay, with no row
			-- that has it.
			IF TG_OP = 'INSERT' THEN
				IF ROW(%3$s) IS NOT NULL THEN
					INSERT INTO %1$s (%2$s, holder) VALUES (%3$s, TG_RELID) ON CONFLICT DO NOTHING;
					IF NOT FOUND THEN
						-- taken; unless by a table that no longer exists (see purge_holder)
						DELETE FROM %1$s k WHERE %8$s
							AND NOT EXISTS (SELECT FROM pg_catalog.pg_class c WHERE c.oid = k.holder);
						INSERT INTO %1$s (%2$s, holder) VALUES (%3$s, TG_RELID);
					END IF;
				END IF;
			ELSIF TG_OP = 'UPDATE' THEN
				IF %7$s THEN
					IF ROW(%4$s) IS NOT NULL AND ROW(%3$s) IS NOT NULL THEN
						DELETE FROM %1$s k WHERE %8$s
							AND NOT EXISTS (SELECT FROM pg_catalog.pg_class c WHERE c.oid = k.holder);
						UPDATE %1$s k SET %6$s WHERE %5$s AND k.holder = TG_RELID;
						IF NOT FOUND THEN
							%11$s
						END IF;
					ELSIF ROW(%4$s) IS NOT NULL THEN
						DELETE FROM %1$s k WHERE %5$s AND k.holder = TG_RELID;
						IF NOT FOUND THEN
							%11$s
						END IF;
					ELSIF ROW(%3$s) IS NOT NULL THEN
						INSERT INTO %1$s (%2$s, holder) VALUES (%3$s, TG_RELID) ON CONFLICT DO NOTHING;
						IF NOT FOUND THEN
							-- taken; unless by a table that no longer exists (see purge_holder)
							DELETE FROM %1$s k WHERE %8$s
								AND NOT EXISTS (SELECT FROM pg_catalog.pg_class c WHERE c.oid = k.holder);
							INSERT INTO %1$s (%2$s, holder) VALUES (%3$s, TG_RELID);
						END IF;
					END IF;
				END IF;
			ELSIF TG_OP = 'DELETE' THEN
				IF ROW(%4$s) IS NOT NULL THEN
					DELETE FROM %1$s k WHERE %5$s AND k.holder = TG_RELID;
					IF NOT FOUND THEN
						%11$s
					END IF;
				END IF;
			ELSIF TG_OP = 'TRUNCATE' THEN
				-- TRUNCATE removes every row, whatever the snapshot; the
				-- statement below removes only the keys the snapshot shows
				IF pg_catalog.current_setting('transaction_isolation') IN ('repeatable read', 'serializable') THEN
					RAISE EXCEPTION 'TRUNCATE of a table with a hierarchy key needs a READ COMMITTED transaction'
						USING ERRCODE = 'feature_not_supported',
							  DETAIL = 'Keys committed by other sessions after this transaction''s snapshot could not be removed.';
				END IF;
				-- it also removes those of rows that another trigger has
				-- put into the table meanwhile
				IF objects.holds_rows(TG_RELID) THEN
					RAISE EXCEPTION 'a trigger has filled "%%" again before its keys could be removed from "%%"', TG_TABLE_NAME, %10$L
						USING ERRCODE = 'triggered_data_change_violation',
							  HINT = pg_catalog.format('Use an AFTER TRUNCATE trigger whose name sorts after %%I.', TG_NAME);
				END IF;
				DELETE FROM %1$s k WHERE k.holder = TG_RELID;
			END IF;
			RETURN NULL;
		END;
		$f$, reg, collist, newlist, oldlist, match_old, set_new, changed, match_new, reg, base,
		missing);
END;
$$;

CREATE FUNCTION create_key(tbl regclass, VARIADIC cols name[]) RETURNS regclass
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
	nsp name;
	base name;
	reg text;
	fn text;
	n int;
	coldefs text;
	collist text;
	owner_name name;
	t regclass;
BEGIN
	PERFORM objects.require_read_committed();
	-- by OID, before the tables are looked up and named: no writes, no new
	-- children, no renames until the key is in place
	PERFORM objects.lock_table(tbl, false, true);
	SELECT n.nspname INTO nsp
	FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
	WHERE c.oid = tbl AND c.relkind = 'r';
	IF NOT FOUND THEN
		RAISE EXCEPTION '"%" is not an ordinary table', tbl;
	END IF;
	-- The registry and its function belong to whoever creates the key, and
	-- the table's owner must be able to bring new children under it.
	IF NOT pg_has_role((SELECT c.relowner FROM pg_class c WHERE c.oid = tbl), 'USAGE') THEN
		RAISE EXCEPTION 'must be owner of table "%"', tbl
			USING ERRCODE = 'insufficient_privilege';
	END IF;
	-- A temporary table goes at session end and an unlogged one is emptied
	-- by crash recovery, without any trigger firing: their keys would stay.
	IF EXISTS (SELECT FROM objects.subclasses(tbl) AS s(relid) JOIN pg_class c ON c.oid = s.relid
			   WHERE c.relkind <> 'r' OR c.relpersistence <> 'p') THEN
		RAISE EXCEPTION 'a hierarchy key is supported on ordinary permanent tables only, which "%" or one of its children is not', tbl
			USING ERRCODE = 'feature_not_supported';
	END IF;

	SELECT count(*),
		   string_agg(format('%I %s%s', a.attname, format_type(a.atttypid, a.atttypmod),
							 CASE WHEN a.attcollation <> 0 AND a.attcollation <> ty.typcollation
								  THEN format(' COLLATE %I.%I', cn.nspname, co.collname) ELSE '' END),
					  ', ' ORDER BY u.ord),
		   string_agg(format('%I', a.attname), ', ' ORDER BY u.ord)
	INTO n, coldefs, collist
	FROM unnest(cols) WITH ORDINALITY AS u(col, ord)
	JOIN pg_attribute a ON a.attrelid = tbl AND a.attname = u.col AND a.attnum > 0 AND NOT a.attisdropped
	JOIN pg_type ty ON ty.oid = a.atttypid
	LEFT JOIN pg_collation co ON co.oid = a.attcollation
	LEFT JOIN pg_namespace cn ON cn.oid = co.collnamespace;
	IF n IS DISTINCT FROM cardinality(cols) OR n = 0 THEN
		RAISE EXCEPTION 'not all of the columns % exist in "%"', cols, tbl;
	END IF;
	-- a trigger does not get to see its value
	IF EXISTS (SELECT FROM pg_attribute a
			   WHERE a.attrelid IN (SELECT objects.subclasses(tbl)) AND a.attname = ANY (cols)
				 AND a.attgenerated = 'v') THEN
		RAISE EXCEPTION 'a virtual generated column cannot be part of a hierarchy key'
			USING ERRCODE = 'feature_not_supported',
				  HINT = 'Make it a STORED generated column.';
	END IF;

	base := objects.key_registry_name(tbl, cols);
	reg := format('%I.%I', nsp, base);
	-- a registry of that name whose hierarchy has been dropped
	IF to_regclass(reg) IS NOT NULL THEN
		PERFORM objects.cleanup_keys(ARRAY[to_regclass(reg)::oid]);
	END IF;
	fn := format('%I.%I', nsp, base || '_sync');

	PERFORM objects.require_rows_visible(tbl);
	EXECUTE format('CREATE TABLE %s (%s, holder regclass NOT NULL, PRIMARY KEY (%s))',
				   reg, coldefs, collist);
	EXECUTE format('COMMENT ON TABLE %s IS %L', reg,
				   format('pg_objects key registry: (%s) is unique across the hierarchy of %s', collist, tbl));
	EXECUTE format('INSERT INTO %s (%s, holder) SELECT %s, tableoid FROM %s WHERE ROW(%s) IS NOT NULL',
				   reg, collist, collist, tbl, collist);

	EXECUTE format('CREATE FUNCTION %s() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER '
				   'SET search_path = pg_catalog, pg_temp AS %L', fn,
				   objects.key_function_body(reg::regclass));

	-- Anyone who may execute the function can attach it to a table of their
	-- own and so write to the registry.
	EXECUTE format('REVOKE ALL ON FUNCTION %s() FROM PUBLIC', fn);
	-- Created by a superuser or a member of the owning role, they would be
	-- that role's: the table's owner could then not bring new children
	-- under the key, which takes the right to execute the function.
	SELECT r.rolname INTO owner_name
	FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner
	WHERE c.oid = tbl AND r.rolname <> current_user;
	IF FOUND THEN
		EXECUTE format('ALTER TABLE %s OWNER TO %I', reg, owner_name);
		EXECUTE format('ALTER FUNCTION %s() OWNER TO %I', fn, owner_name);
	END IF;

	-- No column list: a BEFORE trigger can change a key column that the
	-- UPDATE does not name.  The function compares old and new itself.
	FOR t IN SELECT objects.subclasses(tbl) LOOP
		EXECUTE format('CREATE TRIGGER %I AFTER INSERT OR DELETE OR UPDATE ON %s FOR EACH ROW EXECUTE FUNCTION %s()',
					   'objects_hkey_' || base, t, fn);
		EXECUTE format('CREATE TRIGGER %I AFTER TRUNCATE ON %s FOR EACH STATEMENT EXECUTE FUNCTION %s()',
					   'objects_hkeyt_' || base, t, fn);
	END LOOP;

	PERFORM objects.install_event_trigger();
	RETURN reg::regclass;
END;
$$;
COMMENT ON FUNCTION create_key(regclass, name[]) IS
	'make the given columns unique across the whole inheritance hierarchy rooted at the table; returns the key registry, which foreign keys can reference';

CREATE FUNCTION drop_key(tbl regclass, VARIADIC cols name[]) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
SET client_min_messages = warning
AS $$
DECLARE
	reg regclass;
	nsp name;
	regname name;
	fn regprocedure;
BEGIN
	PERFORM objects.require_read_committed();
	-- By OID, and the hierarchy before the registry, the order in which a
	-- write locks them, and at once with the lock that removing the
	-- triggers takes: readers and writers wait here instead of deadlocking
	-- with it.
	PERFORM objects.lock_table(tbl, true, true);
	reg := objects.key_registry(tbl, VARIADIC cols);
	IF reg IS NULL THEN
		RAISE EXCEPTION 'no hierarchy key on % of "%"', cols, tbl;
	END IF;
	-- a table that merely carries the name is not ours to drop
	IF NOT EXISTS (SELECT FROM pg_description d
				   WHERE d.classoid = 'pg_class'::regclass AND d.objoid = reg AND d.objsubid = 0
					 AND d.description LIKE 'pg\_objects key registry:%') THEN
		RAISE EXCEPTION '"%" is not a key registry', reg
			USING ERRCODE = 'wrong_object_type';
	END IF;
	SELECT n.nspname, c.relname INTO nsp, regname
	FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
	WHERE c.oid = reg;
	-- the function that feeds the registry: the one the table's key trigger
	-- calls; by name only if the table has lost its trigger
	SELECT tg.tgfoid::regprocedure INTO fn FROM pg_trigger tg
	WHERE tg.tgrelid = tbl AND tg.tgname = 'objects_hkey_' || regname;
	IF fn IS NULL THEN
		fn := to_regprocedure(format('%I.%I()', nsp, regname || '_sync'));
	END IF;
	IF fn IS NOT NULL THEN
		EXECUTE format('DROP FUNCTION %s CASCADE', fn);
	END IF;
	EXECUTE format('DROP TABLE %s', reg);
END;
$$;

------------------------------------------------------------------------
-- Automatic adoption of new subclasses
------------------------------------------------------------------------

CREATE FUNCTION leaves_class(pg_ddl_command) RETURNS boolean
	AS 'MODULE_PATHNAME', 'objects_leaves_class' LANGUAGE C STABLE STRICT;
COMMENT ON FUNCTION leaves_class(pg_ddl_command) IS
	'for the event trigger: did the command remove the table from a parent that is a class (NO INHERIT)?';
CREATE FUNCTION changes_owner(pg_ddl_command) RETURNS boolean
	AS 'MODULE_PATHNAME', 'objects_changes_owner' LANGUAGE C STABLE STRICT;
COMMENT ON FUNCTION changes_owner(pg_ddl_command) IS
	'for the event trigger: is the command ALTER TABLE ... OWNER TO?';
CREATE FUNCTION replan_dereferences(tbl regclass) RETURNS void
	AS 'MODULE_PATHNAME', 'objects_replan_dereferences' LANGUAGE C VOLATILE STRICT;
COMMENT ON FUNCTION replan_dereferences(regclass) IS
	'have every session analyze its cached queries that dereference the class again';
CREATE FUNCTION recomputed_columns(pg_ddl_command) RETURNS name[]
	AS 'MODULE_PATHNAME', 'objects_recomputed_columns' LANGUAGE C STABLE STRICT;
COMMENT ON FUNCTION recomputed_columns(pg_ddl_command) IS
	'for the event trigger: the columns whose stored values the command replaced or removed';

/*
 * require_intact(tbl): refuse what ALTER TABLE lets an owner do to a table and
 * what the guarantees given for it do not survive.
 */
CREATE FUNCTION require_intact(tbl regclass) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
	con name;
	col name := objects.self_column(tbl);
	persistence "char";
BEGIN
	-- Since PostgreSQL 19 a CHECK constraint can be made NOT ENFORCED.
	SELECT k.conname INTO con FROM pg_constraint k
	WHERE k.conrelid = tbl AND k.contype = 'c'
	  AND pg_get_constraintdef(k.oid) ~ '(objects\.ref_is_self\(|^CHECK \(\(?objects\.is_of\().* NOT ENFORCED$'
	LIMIT 1;
	IF FOUND THEN
		RAISE EXCEPTION 'constraint "%" of "%" must be enforced', con, tbl
			USING ERRCODE = 'feature_not_supported',
				  DETAIL = 'The identities of a class, and the scopes of references, rest on it.';
	END IF;
	-- below two hierarchies whose identity columns are named differently
	IF col IS NOT NULL AND
	   (SELECT count(DISTINCT substring(pg_get_constraintdef(k.oid) FROM 'objects\.ref_is_self\((.*?), tableoid\)'))
		FROM pg_constraint k WHERE k.conrelid = tbl AND k.contype = 'c') > 1 THEN
		RAISE EXCEPTION 'table "%" cannot have more than one identity column', tbl
			USING ERRCODE = 'feature_not_supported',
				  HINT = 'A table can inherit from two classes only if their identity columns have the same name.';
	END IF;
	IF col IS NOT NULL AND NOT (SELECT a.attnotnull FROM pg_attribute a
								WHERE a.attrelid = tbl AND a.attname = col AND NOT a.attisdropped) THEN
		RAISE EXCEPTION 'identity column "%" of class "%" must be NOT NULL', col, tbl
			USING ERRCODE = 'feature_not_supported';
	END IF;
	-- Emptied by crash recovery without any trigger firing: the keys of the
	-- rows would outlive them, or the rows their keys.
	SELECT c.relpersistence INTO persistence FROM pg_class c WHERE c.oid = tbl;
	IF persistence = 'u' AND
	   (EXISTS (SELECT FROM objects.table_keys(tbl))
		OR EXISTS (SELECT FROM pg_description d
				   WHERE d.classoid = 'pg_class'::regclass AND d.objoid = tbl AND d.objsubid = 0
					 AND d.description LIKE 'pg\_objects key registry:%')) THEN
		RAISE EXCEPTION 'table "%" cannot be unlogged, being part of a hierarchy key', tbl
			USING ERRCODE = 'feature_not_supported';
	END IF;
END;
$$;

CREATE FUNCTION on_ddl() RETURNS event_trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
	r record;
	k record;
	touched oid[];
BEGIN
	IF current_setting('transaction_isolation') IN ('repeatable read', 'serializable') THEN
		-- see require_read_committed(): nothing below can be trusted here, so
		-- find out, without consulting the snapshot, whether this is our
		-- business, and refuse if it is
		IF TG_TAG = 'ALTER SCHEMA' THEN
			-- a rename would leave the bodies of cast functions stale
			PERFORM objects.require_read_committed();
		END IF;
		FOR r IN SELECT d.objid FROM pg_event_trigger_ddl_commands() d
				 WHERE d.classid = 'pg_class'::regclass
				 UNION
				 -- ALTER TYPE ... CASCADE rewrites the tables of the type
				 SELECT c.oid FROM pg_event_trigger_ddl_commands() d
				 JOIN pg_class t ON t.oid = d.objid AND t.relkind = 'c'
				 JOIN pg_class c ON c.reloftype = t.reltype
				 WHERE d.classid = 'pg_class'::regclass LOOP
			IF objects.involved(r.objid) THEN
				PERFORM objects.require_read_committed();
			END IF;
		END LOOP;
		RETURN;
	END IF;
	-- the tables this is about: named, in a schema renamed, or of a type
	-- altered (ALTER TYPE ... CASCADE)
	SELECT array_agg(d.objid) INTO touched FROM pg_event_trigger_ddl_commands() d
	WHERE d.classid = 'pg_class'::regclass;
	IF TG_TAG = 'ALTER TYPE' THEN
		SELECT touched || array_agg(c.oid) INTO touched
		FROM pg_class t JOIN pg_class c ON c.reloftype = t.reltype
		WHERE t.oid = ANY (touched) AND t.relkind = 'c';
	ELSIF TG_TAG = 'ALTER SCHEMA' THEN
		SELECT touched || array_agg(c.oid) INTO touched
		FROM pg_event_trigger_ddl_commands() d
		JOIN pg_class c ON c.relnamespace = d.objid AND c.relkind = 'r'
		WHERE d.classid = 'pg_namespace'::regclass;
	END IF;
	PERFORM objects.repair_casts(coalesce(touched, '{}'));
	FOR r IN SELECT c.oid::regclass AS tbl, objects.recomputed_columns(d.command) AS cols,
					objects.leaves_class(d.command) AS leaves, objects.changes_owner(d.command) AS given
			 FROM pg_event_trigger_ddl_commands() d
			 JOIN pg_class c ON c.oid = ANY (CASE WHEN TG_TAG = 'ALTER TYPE' THEN touched ELSE ARRAY[d.objid] END)
			 WHERE d.classid = 'pg_class'::regclass AND d.command_tag IN ('ALTER TABLE', 'ALTER TYPE')
			   AND c.relkind = 'r'
	LOOP
		-- Cached queries know the attributes of a class they dereference by
		-- number; make them look the names up again.
		PERFORM objects.replan_dereferences(s) FROM objects.subclasses(r.tbl) s
		WHERE objects.self_column(s) IS NOT NULL;
		-- The function that casts references to the class runs with the
		-- rights of whoever uses it.  It has gone to the new owner with the
		-- table, just above, unless the old one had changed it.
		IF r.given THEN
			SELECT p.oid::regprocedure AS fn, p.proowner::regrole AS fowner INTO k
			FROM pg_class c
			JOIN pg_cast ca ON ca.castsource = 'objects.ref'::regtype AND ca.casttarget = c.reltype
			JOIN pg_proc p ON p.oid = ca.castfunc AND p.proowner <> c.relowner
			WHERE c.oid = r.tbl;
			IF FOUND THEN
				RAISE EXCEPTION 'class "%" cannot change hands while the function % that casts references to it is that of %',
					r.tbl, k.fn, k.fowner
					USING ERRCODE = 'object_not_in_prerequisite_state',
						  DETAIL = 'The function has been changed, or replaced by another. It runs with the rights of whoever follows a reference into the class.',
						  HINT = format('To have it made anew: DROP FUNCTION %s CASCADE; SELECT objects.adopt(%L);', k.fn, r.tbl);
			END IF;
		END IF;
		-- ALTER TABLE ... NO INHERIT: the table keeps its objects, but
		-- references scoped to its former class no longer cover them, and
		-- the class's keys no longer bind it.  (The library refuses the
		-- command itself in sessions that have it loaded.)
		IF r.leaves AND objects.self_column(r.tbl) IS NOT NULL THEN
			RAISE EXCEPTION 'class "%" cannot be removed from its hierarchy', r.tbl
				USING ERRCODE = 'feature_not_supported',
					  HINT = 'Create a new table and move the rows instead.';
		END IF;
		-- Values rewritten behind the triggers' back would leave the old
		-- ones in the registry.
		IF cardinality(r.cols) > 0 THEN
			SELECT s AS tbl, c.col INTO k
			FROM objects.subclasses(r.tbl) s, objects.table_keys(s) t, unnest(t.cols) AS c(col)
			WHERE c.col = ANY (r.cols)
			LIMIT 1;
			IF FOUND THEN
				RAISE EXCEPTION 'column "%" of "%" is part of a hierarchy key', k.col, k.tbl
					USING ERRCODE = 'feature_not_supported',
						  HINT = 'Drop the key with objects.drop_key(), alter the column, and create the key again.';
			END IF;
			SELECT s AS tbl, a.attname AS col INTO k
			FROM objects.subclasses(r.tbl) s
			JOIN pg_trigger tg ON tg.tgrelid = s::oid AND tg.tgfoid = 'objects.ri_check()'::regprocedure
			JOIN pg_attribute a ON a.attrelid = tg.tgrelid AND a.attnum = tg.tgattr[0]
			WHERE a.attname = ANY (r.cols)
			LIMIT 1;
			IF FOUND THEN
				RAISE EXCEPTION 'column "%" of "%" is a checked reference', k.col, k.tbl
					USING ERRCODE = 'feature_not_supported',
						  HINT = 'Use objects.unreference(), alter the column, and declare the reference again.';
			END IF;
		END IF;
	END LOOP;
	FOR r IN SELECT DISTINCT d.objid, c.relkind
			 FROM pg_event_trigger_ddl_commands() d JOIN pg_class c ON c.oid = d.objid
			 WHERE d.classid = 'pg_class'::regclass AND c.relkind IN ('r', 'f')
	LOOP
		IF r.relkind = 'f' THEN
			-- its CHECK constraints are not enforced and its rows cannot be
			-- probed, so it cannot hold objects
			IF EXISTS (SELECT FROM pg_inherits i
					   WHERE i.inhrelid = r.objid AND objects.self_column(i.inhparent) IS NOT NULL) THEN
				RAISE EXCEPTION 'foreign table "%" cannot inherit from a class', r.objid::regclass
					USING ERRCODE = 'feature_not_supported';
			END IF;
			-- nor take part in what triggers enforce on its parents
			IF EXISTS (SELECT FROM pg_inherits i
					   JOIN pg_trigger tg ON tg.tgrelid = i.inhparent AND NOT tg.tgisinternal
					   JOIN pg_proc p ON p.oid = tg.tgfoid
					   WHERE i.inhrelid = r.objid
						 AND (tg.tgfoid = 'objects.ri_check()'::regprocedure
							  OR (p.proname LIKE '%\_hkey\_sync' AND p.prosecdef))) THEN
				RAISE EXCEPTION 'foreign table "%" cannot inherit checked references or hierarchy keys', r.objid::regclass
					USING ERRCODE = 'feature_not_supported';
			END IF;
			CONTINUE;
		END IF;
		PERFORM objects.require_intact(r.objid);
		IF objects.self_column(r.objid) IS NOT NULL THEN
			PERFORM objects.adopt(r.objid::regclass);
			PERFORM objects.warn_of_foreign_cast(r.objid::regclass);
		END IF;
		IF EXISTS (SELECT FROM pg_inherits WHERE inhrelid = r.objid) THEN
			PERFORM objects.inherit_triggers(r.objid::regclass);
		END IF;
	END LOOP;
END;
$$;

CREATE FUNCTION purge_holder(regclass, oid) RETURNS void
	AS 'MODULE_PATHNAME', 'objects_purge_holder' LANGUAGE C STRICT;

CREATE FUNCTION register_holder(registry regclass, tbl regclass) RETURNS void
	AS 'MODULE_PATHNAME', 'objects_register_holder' LANGUAGE C STRICT;
COMMENT ON FUNCTION register_holder(regclass, regclass) IS
	'bring a key registry''s record of one table up to date with the rows the table holds';

COMMENT ON FUNCTION purge_holder(regclass, oid) IS
	'forget the keys a dropped table held in a key registry';

/*
 * on_drop(): tables have been dropped.  References to the objects they held
 * get their ON DELETE action (so a referenced subclass cannot simply be
 * dropped), their hierarchy keys are forgotten, and registries left without
 * a hierarchy are removed.
 */
CREATE FUNCTION on_drop() RETURNS event_trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
	r record;
	fed oid[] := '{}';
	found oid[];
BEGIN
	IF current_setting('transaction_isolation') IN ('repeatable read', 'serializable') THEN
		-- see require_read_committed(); the list of dropped objects itself
		-- does not depend on the snapshot
		IF EXISTS (SELECT FROM pg_event_trigger_dropped_objects() g
				   WHERE g.object_type = 'trigger' AND g.address_names[3] LIKE 'objects\_%') THEN
			PERFORM objects.require_read_committed();
		END IF;
		RETURN;
	END IF;
	FOR r IN
		-- address_names, not object_identity: the latter quotes names
		WITH d AS MATERIALIZED (SELECT * FROM pg_event_trigger_dropped_objects())
		SELECT t.objid, t.object_name,
			   EXISTS (SELECT FROM d g WHERE g.object_type = 'trigger'
					   AND g.address_names[1:2] = t.address_names
					   AND g.address_names[3] = 'objects_ref_guard') AS guarded,
			   EXISTS (SELECT FROM d g WHERE g.object_type = 'trigger'
					   AND g.address_names[1:2] = t.address_names
					   AND g.address_names[3] LIKE 'objects\_hkey\_%') AS keyed,
			   ARRAY(SELECT g.address_names[3] FROM d g WHERE g.object_type = 'trigger'
					 AND g.address_names[1:2] = t.address_names
					 AND g.address_names[3] LIKE 'objects\_hkey\_%') AS key_triggers
		FROM d t
		WHERE t.object_type = 'table' AND NOT t.is_temporary
	LOOP
		IF r.guarded THEN
			PERFORM objects.ri_dropped(r.objid, r.object_name::name);
		END IF;
		IF r.keyed THEN
			-- the registries its key triggers fed, by name; only those the
			-- dropping role could touch anyway, so that a look-alike table
			-- of someone else's cannot get in the way
			SELECT array_agg(c.oid ORDER BY c.oid) INTO found
			FROM pg_class c
			JOIN pg_description d ON d.classoid = 'pg_class'::regclass AND d.objoid = c.oid AND d.objsubid = 0
				AND d.description LIKE 'pg\_objects key registry:%'
			JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = 'holder'
				AND a.atttypid = 'regclass'::regtype AND NOT a.attisdropped
			WHERE c.relkind = 'r' AND pg_has_role(c.relowner, 'USAGE')
			  AND ('objects_hkey_' || c.relname = ANY (r.key_triggers)
				   OR 'objects_hkeyt_' || c.relname = ANY (r.key_triggers));
			PERFORM objects.purge_holder(g, r.objid) FROM unnest(found) AS g;
			fed := fed || coalesce(found, '{}');
		END IF;
	END LOOP;
	-- ... and the registries that have just lost a foreign key pointing at
	-- them (its triggers on the registry are among the dropped objects):
	-- that may have been all that kept one whose hierarchy is gone
	SELECT array_agg(DISTINCT c.oid) INTO found
	FROM pg_event_trigger_dropped_objects() g
	JOIN pg_namespace n ON n.nspname = g.address_names[1]
	JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = g.address_names[2] AND c.relkind = 'r'
	JOIN pg_description d ON d.classoid = 'pg_class'::regclass AND d.objoid = c.oid AND d.objsubid = 0
		AND d.description LIKE 'pg\_objects key registry:%'
	WHERE g.object_type = 'trigger' AND cardinality(g.address_names) = 3
	  AND pg_has_role(c.relowner, 'USAGE');
	fed := fed || coalesce(found, '{}');
	IF cardinality(fed) > 0 THEN
		PERFORM objects.cleanup_keys(fed);
	END IF;
END;
$$;

/*
 * The event triggers are deliberately not members of the extension: that way
 * pg_dump emits them at the very end of a dump, after tables, defaults, data
 * and indexes have all been restored verbatim, so a restore never "adopts"
 * a table a second time.  The price: creating them takes a superuser, once
 * per database (the first create_class() or create_key() does it), and a
 * partial dump (pg_dump -n / -t) does not carry them - run this function in
 * the restored database.
 */
CREATE FUNCTION install_event_trigger() RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
	-- one that a dump of version 1.0 has brought does not know ALTER TYPE
	IF EXISTS (SELECT FROM pg_event_trigger e JOIN pg_roles me ON me.rolname = current_user
			   WHERE e.evtname = 'objects_adopt' AND e.evtfoid = 'objects.on_ddl()'::regprocedure
				 AND e.evtenabled IN ('O', 'A') AND NOT 'ALTER TYPE' = ANY (e.evttags) AND me.rolsuper) THEN
		DROP EVENT TRIGGER objects_adopt;
	END IF;
	IF NOT EXISTS (SELECT FROM pg_event_trigger WHERE evtname = 'objects_adopt') THEN
		CREATE EVENT TRIGGER objects_adopt ON ddl_command_end
			WHEN TAG IN ('CREATE TABLE', 'ALTER TABLE', 'CREATE SCHEMA', 'ALTER SCHEMA',
						 'CREATE FOREIGN TABLE', 'ALTER FOREIGN TABLE', 'ALTER TYPE')
			EXECUTE FUNCTION objects.on_ddl();
	END IF;
	IF NOT EXISTS (SELECT FROM pg_event_trigger WHERE evtname = 'objects_dropped') THEN
		CREATE EVENT TRIGGER objects_dropped ON sql_drop
			EXECUTE FUNCTION objects.on_drop();
	END IF;
	-- there by name is not there in effect
	IF EXISTS (SELECT FROM pg_event_trigger e
			   WHERE (e.evtname = 'objects_adopt' AND (e.evtfoid <> 'objects.on_ddl()'::regprocedure
													   OR e.evtevent <> 'ddl_command_end'))
				  OR (e.evtname = 'objects_dropped' AND (e.evtfoid <> 'objects.on_drop()'::regprocedure
														 OR e.evtevent <> 'sql_drop'))
				  OR (e.evtname IN ('objects_adopt', 'objects_dropped') AND e.evtenabled NOT IN ('O', 'A'))) THEN
		RAISE WARNING 'an event trigger of pg_objects is disabled or has been replaced: new tables are not adopted and dropped ones not followed up'
			USING HINT = 'Enable or drop the event triggers objects_adopt and objects_dropped, then run objects.install_event_trigger().';
	END IF;
END;
$$;
COMMENT ON FUNCTION install_event_trigger() IS
	'create the event triggers that adopt new subclasses and guard dropped ones; needed once per database, by a superuser';

-- Once the event triggers exist, every role that creates or drops a table
-- runs functions of this schema.
GRANT USAGE ON SCHEMA @extschema@ TO PUBLIC;
-- like the system catalogs they are derived from
GRANT SELECT ON classes, reference_columns TO PUBLIC;
