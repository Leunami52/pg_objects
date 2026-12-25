-- One test for each defect found when the fixes of version 1.1 were reviewed.
\set SHOW_CONTEXT never
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS pg_objects;
CREATE SCHEMA r2;
SET search_path = r2, objects;
SELECT current_setting('server_version_num')::int >= 180000 AS v18 \gset
\if :v18
\set kind VIRTUAL
\else
\set kind STORED
\endif

-- What a command is refused with; it leaves no trace either way.
CREATE FUNCTION outcome(command text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
	EXECUTE command;
	RAISE EXCEPTION USING MESSAGE = 'accepted';
EXCEPTION WHEN OTHERS THEN
	RETURN SQLERRM;
END $$;

------------------------------------------------------------------------
-- Hierarchy keys: every event takes out exactly one key, or fails
------------------------------------------------------------------------
CREATE TABLE g (id int, k text, st text);
CREATE TABLE gc () INHERITS (g);
SELECT create_key('g', 'k');
CREATE FUNCTION in_step() RETURNS boolean LANGUAGE sql AS $$
	SELECT NOT EXISTS (
		(SELECT k, tableoid::regclass FROM g WHERE k IS NOT NULL EXCEPT ALL SELECT k, holder FROM g_k_hkey)
		UNION ALL
		(SELECT k, holder FROM g_k_hkey EXCEPT ALL SELECT k, tableoid::regclass FROM g)) $$;
CREATE FUNCTION act() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
	EXECUTE TG_ARGV[0] USING CASE WHEN TG_OP = 'DELETE' THEN OLD.id ELSE NEW.id END;
	RETURN NULL;
END $$;
-- a deleted row's key is taken over by a new row, which is deleted again
-- before either of the two events is handled
INSERT INTO g VALUES (2, 'B');
CREATE TRIGGER a_first AFTER DELETE ON g FOR EACH ROW WHEN (pg_trigger_depth() = 0)
	EXECUTE FUNCTION act('DELETE FROM g WHERE id > 3 AND $1 > 0');
WITH d AS (DELETE FROM g WHERE id = 2 RETURNING k) INSERT INTO g SELECT 9, k FROM d;	-- fails
SELECT id, k, in_step() FROM g;
DROP TRIGGER a_first ON g;
-- in what an earlier trigger does to a row whose key did not change, nothing is wrong
CREATE TRIGGER a_first AFTER UPDATE ON g FOR EACH ROW WHEN (NEW.st = 'done')
	EXECUTE FUNCTION act('DELETE FROM g WHERE id = $1');
UPDATE g SET st = 'done';
SELECT count(*), in_step() FROM g;
DROP TRIGGER a_first ON g;
CREATE TRIGGER a_first AFTER INSERT ON g FOR EACH ROW WHEN (NEW.k IS NULL)
	EXECUTE FUNCTION act('UPDATE g SET k = ''K'' || id WHERE id = $1');
INSERT INTO g (id) VALUES (3);
SELECT id, k, in_step() FROM g;
DROP TRIGGER a_first ON g;
CREATE FUNCTION rename_to(i int, name text) RETURNS int LANGUAGE sql VOLATILE AS
	'UPDATE g SET k = name WHERE id = i RETURNING id';
UPDATE g SET st = 'x' WHERE id = 3 RETURNING rename_to(id, 'E');
SELECT id, k, in_step() FROM g;
-- several actions of foreign keys on one row
CREATE TABLE cat (id int PRIMARY KEY, parent int REFERENCES cat ON UPDATE CASCADE, name text);
SELECT create_key('cat', 'parent', 'name');
INSERT INTO cat VALUES (1, 1, 'root'), (2, 1, 'a'), (3, 1, 'b');
UPDATE cat SET id = id + 10, name = name || 'x';
SELECT id, parent, name FROM cat ORDER BY id;
SELECT parent, name FROM cat_parent_name_hkey ORDER BY 2;
CREATE TABLE p2 (id int PRIMARY KEY);
INSERT INTO p2 VALUES (1), (2);
CREATE TABLE m2 (s int REFERENCES p2 ON DELETE SET NULL, r int REFERENCES p2 ON DELETE SET NULL, d int);
SELECT create_key('m2', 's', 'r', 'd');
INSERT INTO m2 VALUES (1, 2, 1);
DELETE FROM p2;
SELECT m2, (SELECT count(*) FROM m2_s_r_d_hkey) AS keys FROM m2;
-- the key is created in the middle of a statement that writes the table
CREATE TABLE u (k int);
INSERT INTO u SELECT i FROM generate_series(1, 3) i
	RETURNING CASE WHEN k = 1 THEN create_key('u', 'k') END;	-- fails
-- values rewritten through the type of a typed table
CREATE TYPE pair AS (k numeric(10,2), v int);
CREATE TABLE ty OF pair;
SELECT create_key('ty', 'k');
SELECT outcome('ALTER TYPE pair ALTER ATTRIBUTE k TYPE numeric(10,0) CASCADE');
SELECT outcome('ALTER TYPE pair ALTER ATTRIBUTE v TYPE bigint CASCADE');
-- (nor in a transaction that cannot look at the rows it has now)
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT outcome('ALTER TYPE pair ALTER ATTRIBUTE k TYPE numeric(10,0) CASCADE') <> 'accepted' AS refused;
ROLLBACK;
DROP TABLE g, cat, m2, p2, ty CASCADE;
DROP TYPE pair;

------------------------------------------------------------------------
-- Classes and references
------------------------------------------------------------------------
CREATE TABLE shape (a int);
SELECT create_class('shape');
CREATE TABLE circle () INHERITS (shape);
-- a stored generated reference is computed anew behind the checks' back
INSERT INTO shape VALUES (1);
CREATE TABLE gr (a int, r ref GENERATED ALWAYS AS (CASE WHEN a > 0 THEN 'shape:1'::ref END) STORED);
SELECT reference('gr', 'r', 'shape');
INSERT INTO gr VALUES (1);
SELECT current_setting('server_version_num')::int < 170000
	OR outcome('ALTER TABLE gr ALTER r SET EXPRESSION AS (''shape:777''::ref)')
	   = 'column "r" of "r2.gr" is a checked reference' AS refused;
-- a row that another trigger, or RETURNING, changes again before its reference is checked
CREATE TABLE own (id int, n int, r ref);
SELECT reference('own', 'r', 'shape');
CREATE FUNCTION again() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
	IF pg_trigger_depth() = 1 THEN EXECUTE TG_ARGV[0] USING NEW.id; END IF;
	RETURN NULL;
END $$;
CREATE TRIGGER a_again AFTER INSERT OR UPDATE ON own FOR EACH ROW
	EXECUTE FUNCTION again('UPDATE own SET n = coalesce(n, 0) + 1 WHERE id = $1');
INSERT INTO own VALUES (1, 0, 'shape:77');	-- fails
INSERT INTO own VALUES (1, 0, NULL), (2, 0, 'shape:1');
UPDATE own SET r = 'shape:77' WHERE id = 1;	-- fails
UPDATE own SET r = 'shape:77', n = 5;	-- fails
SELECT * FROM own ORDER BY id;
CREATE OR REPLACE TRIGGER a_again AFTER INSERT ON own FOR EACH ROW
	EXECUTE FUNCTION again('UPDATE own SET r = ''shape:1'' WHERE id = $1');
INSERT INTO own VALUES (3, 0, 'shape:77');	-- the reference that is there in the end counts
CREATE OR REPLACE TRIGGER a_again AFTER INSERT ON own FOR EACH ROW
	EXECUTE FUNCTION again('DELETE FROM own WHERE id = $1');
INSERT INTO own VALUES (4, 0, 'shape:77');
DROP TRIGGER a_again ON own;
CREATE FUNCTION touch(i int) RETURNS int LANGUAGE sql VOLATILE AS 'UPDATE own SET n = n + 1 WHERE id = i RETURNING n';
INSERT INTO own VALUES (5, 0, 'shape:77') RETURNING touch(id);	-- fails
-- or that a later statement changes before a deferred check
CREATE TABLE later (id int, n int, r ref);
SELECT reference('later', 'r', 'shape', "deferrable" => true);
BEGIN;
SET CONSTRAINTS ALL DEFERRED;
INSERT INTO later VALUES (1, 0, 'shape:77');
UPDATE later SET n = 1;
UPDATE later SET n = 2;
COMMIT;	-- fails
BEGIN;
SET CONSTRAINTS ALL DEFERRED;
INSERT INTO later VALUES (1, 0, 'shape:77'), (2, 0, 'shape:78');
UPDATE later SET n = 1;
UPDATE later SET r = NULL WHERE id = 1;
DELETE FROM later WHERE id = 2;
COMMIT;
SELECT * FROM later;
SELECT * FROM own ORDER BY id;
DROP TABLE own, later;
-- a parent that is no class can be left, a class cannot
CREATE TABLE mix (m int);
CREATE TABLE sub () INHERITS (circle, mix);
SELECT outcome('ALTER TABLE sub NO INHERIT mix'), outcome('ALTER TABLE sub NO INHERIT circle');
ALTER EVENT TRIGGER objects_adopt DISABLE;	-- the library has the same rule
SELECT outcome('ALTER TABLE sub NO INHERIT mix'), outcome('ALTER TABLE sub NO INHERIT circle');
ALTER EVENT TRIGGER objects_adopt ENABLE;
-- a second condition on the identity column is not a second identity
ALTER TABLE shape ADD CHECK (ref_is_self(self, tableoid) AND a > 0);
-- tables that have nothing to do with a class do not matter when it is dropped
CREATE ROLE regress_r2_mallory;
GRANT USAGE, CREATE ON SCHEMA r2 TO regress_r2_mallory;
CREATE TABLE use (r ref);
SELECT reference('use', 'r', 'shape');
SET ROLE regress_r2_mallory;
CREATE TABLE mc (n int);
SELECT create_class('mc');
CREATE TABLE mr (r ref);
SELECT reference('mr', 'r', 'mc');
REVOKE UPDATE ON mr FROM regress_r2_mallory;
RESET ROLE;
DROP TABLE sub;
INSERT INTO circle VALUES (2);
INSERT INTO use SELECT self FROM circle;
DROP TABLE circle;	-- fails: referenced
TRUNCATE use;
DROP TABLE circle;
-- the owner of a referencing table needs no right to UPDATE it for deletes to cascade
SET ROLE regress_r2_mallory;
SELECT unreference('mr', 'r');
SELECT reference('mr', 'r', 'mc', 'cascade');
REVOKE UPDATE ON mr FROM regress_r2_mallory;
INSERT INTO mc VALUES (1);
INSERT INTO mr SELECT self FROM mc;
DELETE FROM mc;
SELECT count(*) FROM mr;
RESET ROLE;
-- a superuser makes a class of somebody else's table
SET ROLE regress_r2_mallory;
CREATE TABLE theirs (n int);
RESET ROLE;
SELECT create_class('theirs');
SELECT relowner::regrole FROM pg_class WHERE oid = 'theirs_self_seq'::regclass;
-- a cast function that is not in its original state does not change hands quietly
SET ROLE regress_r2_mallory;
CREATE OR REPLACE FUNCTION theirs(ref) RETURNS theirs LANGUAGE sql STABLE PARALLEL SAFE
	AS 'SELECT objects.deref($1, NULL::r2.theirs) LIMIT 1';
RESET ROLE;
CREATE ROLE regress_r2_alice;
ALTER TABLE theirs OWNER TO regress_r2_alice;	-- fails
DROP FUNCTION theirs(ref) CASCADE;
SELECT adopt('theirs');
ALTER TABLE theirs OWNER TO regress_r2_alice;
SELECT proowner::regrole FROM pg_proc WHERE oid = 'theirs(ref)'::regprocedure;
-- nor is one of somebody else's repaired in passing
SET ROLE regress_r2_mallory;
SET check_function_bodies = off;
CREATE OR REPLACE FUNCTION mc(ref) RETURNS mc LANGUAGE sql STABLE PARALLEL SAFE
	AS 'SELECT objects.deref($1, NULL::nope)';
RESET check_function_bodies;
RESET ROLE;
CREATE TABLE unrelated (a int);
SELECT prosrc FROM pg_proc WHERE oid = 'mc(ref)'::regprocedure;
ALTER TABLE mc ADD COLUMN o int;
SELECT prosrc FROM pg_proc WHERE oid = 'mc(ref)'::regprocedure;
-- the owner of a class changes it without its subclass, which is another's
CREATE TABLE above (n int);
SELECT create_class('above');
CREATE TABLE below () INHERITS (above);
ALTER TABLE ONLY above OWNER TO regress_r2_mallory;
ALTER TABLE below OWNER TO regress_r2_alice;
SET ROLE regress_r2_mallory;
ALTER TABLE ONLY above ALTER COLUMN n SET DEFAULT 1;
RESET ROLE;
DROP TABLE below, above;
DROP TABLE mr, mc, theirs, unrelated;
DROP TABLE use, gr, mix, shape;

------------------------------------------------------------------------
-- Dereferences
------------------------------------------------------------------------
-- a virtual column that fails does not matter to who reads another one
CREATE TABLE city (cname text, size int, density int GENERATED ALWAYS AS (1000 / nullif(size, 7)) :kind);
SELECT create_class('city');
CREATE TABLE port () INHERITS (city);
INSERT INTO city VALUES ('some', 10);
\if :v18
INSERT INTO city VALUES ('zero', 0);
\endif
CREATE TABLE visit AS SELECT row_number() OVER (ORDER BY size DESC)::int AS id, self AS r FROM city;
SELECT count(r ->> 'cname') = count(*) AS late FROM visit;
SET pg_objects.deref_join = off;
SELECT count((r::city).cname) = count(*) AS off FROM visit;
SELECT (r::city).density, r ->> 'density' AS late, to_json(r) ->> 'density' AS json FROM visit WHERE id = 1;
SET pg_objects.deref_join = on;
SELECT count((r::city).cname) = count(*) AS joined FROM visit;
SELECT NOT :'v18' OR outcome('SELECT (r::city).density FROM visit') = 'division by zero' AS fails;
DELETE FROM visit WHERE id = 2;

-- what a subquery, a view or a CTE calls a column can fail all the same
CREATE TABLE note (id int, good boolean, target text);
INSERT INTO note SELECT id, true, r::text FROM visit;
INSERT INTO note VALUES (3, false, 'no reference');
CREATE VIEW nv AS SELECT id, good, target::ref AS tr FROM note;
SELECT count(CASE WHEN good THEN (tr::city).cname END) FROM nv;
SELECT count((tr::city).cname) FILTER (WHERE good) FROM (SELECT good, target::ref AS tr FROM note) s;
WITH c AS (SELECT good, target::ref AS tr FROM note) SELECT count(CASE WHEN good THEN (tr::city).cname END) FROM c;
-- (UNION ALL computes its columns for every row, with or without us)
EXPLAIN (COSTS OFF) SELECT (tr::city).cname FROM (SELECT target::ref AS tr FROM note UNION ALL SELECT r FROM visit) s;
SELECT count(CASE WHEN good THEN (tr::city).cname END) FROM nv JOIN (SELECT 3 AS id UNION SELECT 1) i USING (id);
-- a column that is stored is still joined, through all of these
CREATE VIEW vv AS SELECT id, r AS vr FROM visit;
EXPLAIN (COSTS OFF) SELECT (vr::city).cname FROM vv;
EXPLAIN (COSTS OFF) WITH c AS (SELECT * FROM vv) SELECT (vr::city).cname FROM c;

-- a cached query looks the names up again when the class has changed
RESET pg_objects.deref_join;
CREATE TABLE item (nm text, price int);
SELECT create_class('item');
INSERT INTO item VALUES ('x', 100), ('y', 100);
CREATE TABLE line AS SELECT row_number() OVER (ORDER BY nm)::int AS id, self AS r FROM item;
CREATE FUNCTION price(r ref) RETURNS int LANGUAGE plpgsql AS $$ BEGIN RETURN (r::item).price; END $$;
PREPARE cost AS SELECT (r::item).price FROM line WHERE id = 1;
PREPARE direct AS SELECT (deref(r, NULL::item)).price, price(r) FROM line WHERE id = 1;
EXECUTE cost; EXECUTE direct;
ALTER TABLE item RENAME price TO price_old;
ALTER TABLE item ADD COLUMN price int DEFAULT 7;
EXECUTE cost; EXECUTE direct;
ALTER TABLE item DROP COLUMN price_old;
EXECUTE cost; EXECUTE direct;
DEALLOCATE ALL;

-- a cursor that failed in a savepoint uses nothing any more
CREATE FUNCTION boom(i int) RETURNS int LANGUAGE plpgsql AS $$
BEGIN IF i = 2 THEN RAISE EXCEPTION 'boom'; END IF; RETURN i; END $$;
SET pg_objects.deref_join = off;
BEGIN;
DECLARE c CURSOR FOR SELECT (r::item).nm, boom(id) FROM line ORDER BY id;
FETCH 1 FROM c;
SAVEPOINT s;
FETCH 1 FROM c;	-- fails
ROLLBACK TO s;
ALTER TABLE item ADD COLUMN a1 int;
ROLLBACK;
-- one that did not fail keeps the class locked, and in use
BEGIN;
DECLARE c CURSOR FOR SELECT id, (r::item).nm FROM line ORDER BY id;
SAVEPOINT s;
FETCH 1 FROM c;
ROLLBACK TO s;
SELECT count(*) AS locks FROM pg_locks WHERE pid = pg_backend_pid() AND relation = 'item'::regclass;
SELECT outcome('TRUNCATE item');
FETCH 1 FROM c;
CLOSE c;
TRUNCATE item;
ROLLBACK;

-- the index is replaced in a savepoint that is rolled back
BEGIN;
DECLARE c CURSOR FOR SELECT id, (r::item).nm FROM line ORDER BY id;
SAVEPOINT s;
REINDEX TABLE item;
FETCH 1 FROM c;
ROLLBACK TO s;
FETCH 1 FROM c;
COMMIT;

-- a cast function that runs as its owner is not looked through
CREATE TABLE vault (nm text, len int GENERATED ALWAYS AS (length(nm)) :kind);
SELECT create_class('vault');
INSERT INTO vault VALUES ('gold');
CREATE TABLE door AS SELECT self AS r FROM vault;
ALTER FUNCTION vault(ref) SECURITY DEFINER;
GRANT USAGE ON SCHEMA r2 TO regress_r2_alice;
GRANT SELECT ON door TO regress_r2_alice;
SET ROLE regress_r2_alice;
SELECT (r::vault).nm, (r::vault).len FROM door;
SELECT (deref(r, NULL::vault)).nm FROM door;	-- fails
RESET ROLE;

-- a function that dereferences, called for every row by a command that
-- rewrites the table and then its indexes
CREATE TABLE peer (nm text, sz int, p ref);
SELECT create_class('peer');
INSERT INTO peer VALUES ('x', 1, 'peer:1');
CREATE FUNCTION there(r ref) RETURNS boolean LANGUAGE plpgsql IMMUTABLE AS $$ BEGIN RETURN objects.ref_exists(r); END $$;
ALTER TABLE peer ADD CHECK (there(p)), ALTER sz TYPE bigint;
CREATE INDEX ON peer (there(p));
CREATE FUNCTION not_there(r ref) RETURNS boolean LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN RETURN r OPERATOR(objects.->>) 'nm' IS NULL AND (r::r2.peer).nm IS NULL AND NOT objects.ref_exists(r); END $$;
ALTER TABLE peer DROP CONSTRAINT peer_p_check;
UPDATE peer SET p = 'peer:99';
ALTER TABLE peer ADD CHECK (not_there(p)), ALTER sz TYPE int;
CREATE INDEX ON peer (not_there(p));

-- a probe kept at hand notices that the class named by the cast is no longer readable
CREATE TABLE sc () INHERITS (item);
INSERT INTO sc (nm, price) VALUES ('s', 1);
GRANT USAGE ON SCHEMA r2 TO regress_r2_alice;
GRANT SELECT ON item TO regress_r2_alice;
CREATE FUNCTION nm(r ref) RETURNS text LANGUAGE plpgsql AS $$ BEGIN RETURN (r::item).nm; END $$;
CREATE FUNCTION lock_out() RETURNS void LANGUAGE sql SECURITY DEFINER
	SET search_path = r2 AS 'REVOKE SELECT ON item FROM regress_r2_alice';
SELECT self AS s FROM sc \gset
BEGIN;
SET LOCAL ROLE regress_r2_alice;
SELECT nm(:'s');
SELECT lock_out();
SELECT nm(:'s');	-- fails
ROLLBACK;

\set ECHO none
SET client_min_messages = error;
DROP SCHEMA r2 CASCADE;
DROP OWNED BY regress_r2_mallory, regress_r2_alice;
DROP ROLE regress_r2_mallory, regress_r2_alice;
