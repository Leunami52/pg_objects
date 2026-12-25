/* pg_objects--1.0--1.1.sql */

\echo Use "ALTER EXTENSION pg_objects UPDATE TO '1.1'" to load this file. \quit

/*
 * The definitions below are those of pg_objects--1.1.sql, verbatim;
 * test/upgrade.sh verifies that an upgraded database and a new one are alike.
 */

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
CREATE OR REPLACE FUNCTION adopt(tbl regclass) RETURNS void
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
CREATE OR REPLACE FUNCTION rebind_casts() RETURNS void
LANGUAGE sql
SET search_path = pg_catalog, pg_temp
AS 'SELECT objects.repair_casts()';

/*
 * create_class(tbl, col): turn an inheritance hierarchy rooted at tbl into
 * a class hierarchy by giving every row an identity.
 */
CREATE OR REPLACE FUNCTION create_class(tbl regclass, col name DEFAULT 'self') RETURNS void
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

/*
 * inherit_triggers(tbl): triggers are not inherited, so copy our integrity
 * triggers from the parents of a new child table.  Idempotent.
 */
CREATE OR REPLACE FUNCTION inherit_triggers(tbl regclass) RETURNS void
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

CREATE OR REPLACE FUNCTION inherit_triggers_from_parents(tbl regclass, fresh boolean DEFAULT true) RETURNS void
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
CREATE OR REPLACE FUNCTION key_registry(tbl regclass, VARIADIC cols name[]) RETURNS regclass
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

CREATE OR REPLACE FUNCTION create_key(tbl regclass, VARIADIC cols name[]) RETURNS regclass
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

CREATE OR REPLACE FUNCTION on_ddl() RETURNS event_trigger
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

/*
 * The event triggers are deliberately not members of the extension: that way
 * pg_dump emits them at the very end of a dump, after tables, defaults, data
 * and indexes have all been restored verbatim, so a restore never "adopts"
 * a table a second time.  The price: creating them takes a superuser, once
 * per database (the first create_class() or create_key() does it), and a
 * partial dump (pg_dump -n / -t) does not carry them - run this function in
 * the restored database.
 */
CREATE OR REPLACE FUNCTION install_event_trigger() RETURNS void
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

------------------------------------------------------------------------
-- What version 1.0 has made in this database
------------------------------------------------------------------------

/*
 * The trigger functions of existing hierarchy keys get the current body.
 * They are nobody's extension members, and an extension script may replace
 * its own members only, so each joins for that one moment.  Owner and
 * privileges stay as they are.
 */
DO $do$
DECLARE
	r record;
BEGIN
	FOR r IN
		SELECT p.oid::regprocedure AS fn, c.oid::regclass AS registry
		FROM pg_catalog.pg_class c
		JOIN pg_catalog.pg_description d ON d.classoid = 'pg_catalog.pg_class'::regclass
			AND d.objoid = c.oid AND d.objsubid = 0
			AND d.description LIKE 'pg\_objects key registry:%'
		JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attname = 'holder'
			AND a.atttypid = 'pg_catalog.regclass'::regtype AND NOT a.attisdropped
		JOIN pg_catalog.pg_proc p ON p.pronamespace = c.relnamespace AND p.proname = c.relname || '_sync'
			AND p.pronargs = 0 AND p.proowner = c.relowner AND p.prosecdef
			AND p.prorettype = 'pg_catalog.trigger'::regtype
		WHERE c.relkind = 'r'
		ORDER BY c.oid
	LOOP
		BEGIN
			EXECUTE pg_catalog.format('ALTER EXTENSION pg_objects ADD FUNCTION %s', r.fn);
			EXECUTE pg_catalog.format('CREATE OR REPLACE FUNCTION %s RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER '
									  'SET search_path = pg_catalog, pg_temp AS %L',
									  r.fn, objects.key_function_body(r.registry));
			EXECUTE pg_catalog.format('ALTER EXTENSION pg_objects DROP FUNCTION %s', r.fn);
		EXCEPTION WHEN OTHERS THEN
			-- not a registry of ours, or a damaged one: no reason to
			-- withhold the rest of the update
			RAISE WARNING 'the trigger function % of hierarchy key registry "%" could not be updated: %', r.fn, r.registry, SQLERRM;
		END;
	END LOOP;
END;
$do$;

/*
 * Version 1.0 used a cast function it found under the right name and with the
 * right body, whoever owned it; the owner could then change what it does.
 * Those still in their original state go to the owner of their class.  The
 * others are for a human to look at.
 */
-- The event trigger has a new command to listen to.  The event triggers are
-- not members of the extension, so that pg_dump saves them.
DO $do$
DECLARE
	r record;
BEGIN
	IF EXISTS (SELECT FROM pg_catalog.pg_event_trigger WHERE evtname = 'objects_adopt') THEN
		PERFORM objects.install_event_trigger();
		FOR r IN
			SELECT e.evtname FROM pg_catalog.pg_event_trigger e
			JOIN pg_catalog.pg_depend d ON d.classid = 'pg_catalog.pg_event_trigger'::regclass
				AND d.objid = e.oid AND d.deptype = 'e'
			WHERE e.evtname IN ('objects_adopt', 'objects_dropped')
		LOOP
			EXECUTE pg_catalog.format('ALTER EXTENSION pg_objects DROP EVENT TRIGGER %I', r.evtname);
		END LOOP;
	END IF;
END;
$do$;

/*
 * Version 1.0 could lose a key, or keep one that no row has, and passed it
 * over; from now on a missing key is an error.  Bring every registry in step
 * with its tables.
 */
DO $do$
DECLARE
	r record;
BEGIN
	FOR r IN
		SELECT DISTINCT c.oid::regclass AS registry, tg.tgrelid::regclass AS tbl
		FROM pg_catalog.pg_class c
		JOIN pg_catalog.pg_description d ON d.classoid = 'pg_catalog.pg_class'::regclass
			AND d.objoid = c.oid AND d.objsubid = 0
			AND d.description LIKE 'pg\_objects key registry:%'
		JOIN pg_catalog.pg_proc p ON p.pronamespace = c.relnamespace AND p.proname = c.relname || '_sync'
			AND p.pronargs = 0 AND p.proowner = c.relowner
		JOIN pg_catalog.pg_trigger tg ON tg.tgfoid = p.oid AND tg.tgname = 'objects_hkey_' || c.relname
		WHERE c.relkind = 'r'
	LOOP
		BEGIN
			PERFORM objects.register_holder(r.registry, r.tbl);
		EXCEPTION WHEN OTHERS THEN
			RAISE WARNING 'the keys of "%" in "%" could not be checked: %', r.tbl, r.registry, SQLERRM
				USING HINT = 'Resolve the cause and run objects.register_holder() for them.';
		END;
	END LOOP;
END;
$do$;

-- Version 1.0 could let in a checked reference to an object that does not exist.
DO $do$
DECLARE
	r record;
	dangling objects.ref;
BEGIN
	FOR r IN SELECT "table" AS tbl, "column" AS col FROM objects.reference_columns WHERE checked LOOP
		BEGIN
			EXECUTE pg_catalog.format('SELECT %1$I FROM ONLY %2$s WHERE %1$I IS NOT NULL AND NOT objects.ref_exists(%1$I) LIMIT 1',
									  r.col, r.tbl) INTO dangling;
			IF dangling IS NOT NULL THEN
				RAISE WARNING 'checked reference "%" of "%" refers to objects that do not exist, such as %', r.col, r.tbl, dangling
					USING HINT = pg_catalog.format('To find them: SELECT * FROM ONLY %s WHERE NOT objects.ref_exists(%I)', r.tbl, r.col);
			END IF;
		EXCEPTION WHEN OTHERS THEN
			RAISE WARNING 'checked reference "%" of "%" could not be verified: %', r.col, r.tbl, SQLERRM;
		END;
	END LOOP;
END;
$do$;

SELECT objects.rebind_casts();
SELECT objects.warn_of_foreign_cast(c.oid::regclass)
FROM pg_catalog.pg_class c
WHERE c.relkind = 'r'
  AND EXISTS (SELECT FROM pg_catalog.pg_cast ca
			  WHERE ca.castsource = 'objects.ref'::regtype AND ca.casttarget = c.reltype);

-- States that are refused from now on, if there are any already.
DO $do$
DECLARE
	t regclass;
BEGIN
	FOR t IN SELECT c.oid::regclass FROM pg_catalog.pg_class c
			 WHERE c.relkind = 'r' AND c.relnamespace <> 'pg_catalog'::regnamespace
			   AND (c.relchecks > 0 OR c.relhastriggers OR c.relpersistence = 'u')
	LOOP
		BEGIN
			PERFORM objects.require_intact(t);
		EXCEPTION WHEN OTHERS THEN
			RAISE WARNING '%', SQLERRM;
		END;
	END LOOP;
	FOR t IN SELECT DISTINCT tg.tgrelid::regclass
			 FROM pg_catalog.pg_trigger tg
			 JOIN pg_catalog.pg_attribute a ON a.attrelid = tg.tgrelid AND a.attgenerated = 'v'
			 WHERE a.attname = ANY (ARRAY(SELECT pg_catalog.unnest(k.cols) FROM objects.table_keys(tg.tgrelid) k))
	LOOP
		RAISE WARNING 'a hierarchy key of "%" includes a virtual generated column and is not enforced', t;
	END LOOP;
END;
$do$;
