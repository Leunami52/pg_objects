-- One test for each defect fixed in version 1.1.
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS pg_objects;
CREATE SCHEMA hd;
SET search_path = hd, public, objects;
\set SHOW_CONTEXT never
SELECT current_setting('server_version_num')::int AS version,
	   current_setting('server_version_num')::int >= 180000 AS v18 \gset

-- What a command is refused with; it leaves no trace either way.
CREATE FUNCTION outcome(cmd text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
	EXECUTE cmd;
	RAISE EXCEPTION 'accepted';
EXCEPTION WHEN OTHERS THEN
	RETURN SQLERRM;
END $$;

------------------------------------------------------------------------
-- The planner's joins
------------------------------------------------------------------------
CREATE TABLE city (cname text, size int);
SELECT create_class('city');
CREATE TABLE port (docks int) INHERITS (city);
INSERT INTO city VALUES ('Bern', 1);
INSERT INTO port (cname, size, docks) VALUES ('Kiel', 2, 9);
CREATE TABLE visit AS SELECT row_number() OVER (ORDER BY cname)::int AS id, self AS r FROM city;
SET pg_objects.deref_join = on;

-- a cached query meets another type, and no column, where it was analyzed with an integer
PREPARE sizes AS SELECT id, (r::city).size FROM visit ORDER BY id;
EXECUTE sizes;
ALTER TABLE city ALTER COLUMN size TYPE text USING repeat('x', 100);
EXECUTE sizes;	-- fails
SELECT id, length((r::city).size), (r::city).size IS NULL AS isnull FROM visit ORDER BY id;
ALTER TABLE city DROP COLUMN size;
EXECUTE sizes;
DEALLOCATE sizes;

-- a reference that cannot be computed stays behind the CASE, FILTER or WHERE that guards it
CREATE TABLE note (id int, good boolean, target text);
INSERT INTO note SELECT id, true, r::text FROM visit;
INSERT INTO note VALUES (3, false, 'no reference');
SELECT id, CASE WHEN good THEN (target::ref::city).cname END AS cname FROM note ORDER BY id;
SELECT count((target::ref::city).cname) FILTER (WHERE good) FROM note;
-- what cannot fail is still joined
EXPLAIN (COSTS OFF) SELECT ((CASE WHEN id = 1 THEN r END)::city).cname FROM visit;

-- the order of a sorted input is kept, unless the query orders its result itself
EXPLAIN (COSTS OFF) SELECT (r::city).cname FROM (SELECT r FROM visit ORDER BY id DESC) v;
EXPLAIN (COSTS OFF) SELECT string_agg((r::city).cname, ',') FROM (SELECT r FROM visit ORDER BY id DESC) v;
EXPLAIN (COSTS OFF) SELECT string_agg((u::city).cname, ',') FROM unnest('{city:1,city:2}'::ref[]) u;

-- UPDATE ... WHERE CURRENT OF finds its row
BEGIN;
DECLARE c CURSOR FOR SELECT id, (r::city).cname FROM visit;
FETCH 1 FROM c;
UPDATE visit SET id = id + 10 WHERE CURRENT OF c;
ROLLBACK;

-- rows that are locked, and looked at again after waiting, are not joined through a LATERAL subquery
EXPLAIN (COSTS OFF)
SELECT * FROM visit v, LATERAL (SELECT (q.r::city).cname FROM (SELECT v.r OFFSET 0) q, visit w) x FOR UPDATE OF v;

-- the time to plan does not multiply with each step of a path
CREATE TABLE node (label text, up ref);
SELECT create_class('node');
SET statement_timeout = '20s';
SELECT format('EXPLAIN (COSTS OFF) SELECT %s(CASE WHEN random() < 2 THEN r END)%s.label FROM visit',
			  repeat('(', 25), repeat('::node).up', 24) || '::node)') AS deep \gset
\o /dev/null
:deep;
\o
RESET statement_timeout;

-- a join calls no function, but does not serve who may not call it
CREATE ROLE regress_hd_reader;
GRANT USAGE ON SCHEMA hd TO regress_hd_reader;
GRANT SELECT ON visit, city TO regress_hd_reader;
SET ROLE regress_hd_reader;
PREPARE names AS SELECT (r::city).cname FROM visit ORDER BY 1;
EXECUTE names;
RESET ROLE;
REVOKE EXECUTE ON FUNCTION city(ref) FROM PUBLIC;
SET ROLE regress_hd_reader;
EXECUTE names;	-- fails
RESET ROLE;
GRANT EXECUTE ON FUNCTION city(ref) TO PUBLIC;
-- the second argument of deref() is evaluated if it is an expression
SELECT (deref(r, CASE WHEN 1 / (id - id) = 1 THEN NULL::city END)).cname FROM visit;	-- fails
RESET pg_objects.deref_join;

------------------------------------------------------------------------
-- What a dereference returns
------------------------------------------------------------------------
-- (virtual columns exist since version 18; before, the same with stored ones)
\if :v18
\set kind VIRTUAL
\else
\set kind STORED
\endif
CREATE TABLE shape (a int, area int GENERATED ALWAYS AS (a * a) :kind);
SELECT create_class('shape');
CREATE TABLE solid (b int, vol int GENERATED ALWAYS AS (a * b) :kind) INHERITS (shape);
CREATE TABLE odd (area int GENERATED ALWAYS AS (a * 1000) :kind) INHERITS (shape);
INSERT INTO shape (a) VALUES (2);
INSERT INTO solid (a, b) VALUES (3, 5);
INSERT INTO odd (a) VALUES (4);
SELECT self, (self::shape).area = s.area AS as_shape, (self::shape)::text = s::text AS whole_row,
	   (self::solid).vol, self ->> 'vol' AS vol_text
FROM shape s ORDER BY a;
SELECT (self::odd).area, self ->> 'area' AS late, to_json(self) ->> 'area' AS json FROM odd;
CREATE INDEX ON shape (a);
SELECT count(*) FROM shape s, generate_series(1, 200) g WHERE self ->> 'area' IS NULL OR (self::shape).area <> s.area;

-- a row stored elsewhere is complete, also if its class got columns after it was written
CREATE TABLE item (x int);
SELECT create_class('item');
INSERT INTO item VALUES (1);
ALTER TABLE item ADD COLUMN y int DEFAULT 42;
CREATE TABLE archive AS SELECT self::item AS o FROM item;
VACUUM FULL item;
SELECT (o).x, (o).y FROM archive;

-- the lock on the class outlives a cursor that fails
CREATE FUNCTION probe(r ref, n int) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
	IF n = 2 THEN RAISE EXCEPTION 'n is 2'; END IF;
	RETURN ref_exists(r);
END $$;
BEGIN;
DECLARE c CURSOR FOR SELECT probe(r, id) FROM visit ORDER BY id;
FETCH 1 FROM c;
SAVEPOINT s;
FETCH 1 FROM c;	-- fails
ROLLBACK TO s;
SELECT count(*) AS locks FROM pg_locks
WHERE pid = pg_backend_pid() AND relation = 'city'::regclass;
COMMIT;

------------------------------------------------------------------------
-- Whose cast function is it?
------------------------------------------------------------------------
CREATE ROLE regress_hd_other;
GRANT USAGE, CREATE ON SCHEMA hd TO regress_hd_other;
CREATE TABLE prize (x int);
SET ROLE regress_hd_other;
CREATE FUNCTION prize(ref) RETURNS prize LANGUAGE sql STABLE PARALLEL SAFE
	AS 'SELECT objects.deref($1, NULL::hd.prize)';
RESET ROLE;
SELECT create_class('prize');	-- fails
DROP FUNCTION prize(ref);
SELECT create_class('prize');
SELECT proowner = (SELECT relowner FROM pg_class WHERE oid = 'prize'::regclass) AS owners_own
FROM pg_proc WHERE oid = 'prize(ref)'::regprocedure;
-- a table that changes hands takes the function along
ALTER TABLE prize OWNER TO regress_hd_other;
SELECT proowner::regrole FROM pg_proc WHERE oid = 'prize(ref)'::regprocedure;
ALTER TABLE prize RENAME TO award;
SELECT proowner::regrole, prosrc FROM pg_proc WHERE oid = 'award(ref)'::regprocedure;
-- one that belongs to somebody else and is not as it was made is left alone
CREATE ROLE regress_hd_third;
ALTER FUNCTION award(ref) OWNER TO regress_hd_third;
UPDATE pg_proc SET prosrc = prosrc || ' LIMIT 1' WHERE oid = 'award(ref)'::regprocedure;
ALTER TABLE award ADD COLUMN y int;
SELECT proowner::regrole, prosrc FROM pg_proc WHERE oid = 'award(ref)'::regprocedure;
DROP TABLE award CASCADE;

------------------------------------------------------------------------
-- Hierarchy keys and triggers of the user's own
------------------------------------------------------------------------
CREATE TABLE acct (email text, seen int DEFAULT 0);
CREATE TABLE vip () INHERITS (acct);
SELECT create_key('acct', 'email');
CREATE FUNCTION meddle() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
	IF pg_trigger_depth() = 1 THEN
		EXECUTE format(replace(TG_ARGV[0], 'TBL', TG_TABLE_NAME)) USING NEW.email;
	END IF;
	RETURN NULL;
END $$;
-- fires first, and changes the key: refused
CREATE TRIGGER a_first AFTER INSERT OR UPDATE OF email ON acct FOR EACH ROW
	EXECUTE FUNCTION meddle('UPDATE ONLY TBL SET email = lower(email) WHERE email = $1');
INSERT INTO acct VALUES ('Ann@x');	-- fails
INSERT INTO acct VALUES ('bob@x');	-- unchanged by the trigger
UPDATE acct SET email = 'Bob@x' WHERE email = 'bob@x';	-- fails
SELECT email, holder FROM acct_email_hkey ORDER BY 1;
-- fires after the key's trigger: fine
ALTER TRIGGER a_first ON acct RENAME TO z_last;
INSERT INTO acct VALUES ('Ann@x');
INSERT INTO vip VALUES ('ann@x');	-- fails: duplicate
SELECT email, holder FROM acct_email_hkey ORDER BY 1;
DROP TRIGGER z_last ON acct;
-- fires first, and changes something else: fine
CREATE TRIGGER a_first AFTER INSERT OR UPDATE OF email ON acct FOR EACH ROW
	EXECUTE FUNCTION meddle('UPDATE ONLY TBL SET seen = seen + 1 WHERE email = $1');
INSERT INTO acct VALUES ('cid@x');
UPDATE acct SET email = 'cyd@x' WHERE email = 'cid@x';
SELECT a.email, seen, holder FROM acct a LEFT JOIN acct_email_hkey k USING (email) ORDER BY 1;
DROP TRIGGER a_first ON acct;
-- fires first, and deletes the row: refused
CREATE TRIGGER a_first AFTER INSERT ON acct FOR EACH ROW
	EXECUTE FUNCTION meddle('DELETE FROM ONLY TBL WHERE email = $1');
INSERT INTO acct VALUES ('dan@x');	-- fails
DROP TRIGGER a_first ON acct;
-- so may a function in RETURNING
CREATE FUNCTION upcase(e text) RETURNS text LANGUAGE sql VOLATILE AS
	$$ UPDATE ONLY acct SET email = upper(email) WHERE email = e RETURNING email $$;
WITH i AS (INSERT INTO acct VALUES ('eve@x') RETURNING email) SELECT upcase(email) FROM i;
SELECT count(*) AS unregistered FROM acct a WHERE NOT EXISTS (SELECT FROM acct_email_hkey k WHERE k.email = a.email);
SELECT count(*) AS ghosts FROM acct_email_hkey k WHERE NOT EXISTS (SELECT FROM acct a WHERE a.email = k.email);
-- a table filled again while it is truncated
CREATE FUNCTION reseed() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO acct VALUES ('seed@x'); RETURN NULL; END $$;
CREATE TRIGGER a_first AFTER TRUNCATE ON acct EXECUTE FUNCTION reseed();
TRUNCATE acct;	-- fails
ALTER TRIGGER a_first ON acct RENAME TO z_last;
TRUNCATE acct;
SELECT email, holder FROM acct_email_hkey;
-- a key written while the trigger was off is missed, not passed over
ALTER TABLE acct DISABLE TRIGGER USER;
INSERT INTO acct VALUES ('off@x');
ALTER TABLE acct ENABLE TRIGGER USER;
UPDATE acct SET email = 'on@x' WHERE email = 'off@x';	-- fails
SELECT register_holder('acct_email_hkey', 'acct');
UPDATE acct SET email = 'on@x' WHERE email = 'off@x';
INSERT INTO vip VALUES ('on@x');	-- fails: duplicate
-- several changes of a row that are merely queued are fine: here by the
-- actions of foreign keys and of references
CREATE TABLE emp (id int PRIMARY KEY, email text,
	mentor int REFERENCES emp ON DELETE SET NULL, lead int REFERENCES emp ON DELETE CASCADE,
	boss ref, owner ref);
SELECT create_class('emp');
SELECT reference('emp', 'boss', 'emp', 'set null'), reference('emp', 'owner', 'emp', 'cascade');
SELECT create_key('emp', 'email');
INSERT INTO emp SELECT i, 'e' || i, CASE WHEN i = 3 THEN 1 END, CASE WHEN i = 3 THEN 2 END FROM generate_series(1, 7) i;
DELETE FROM emp WHERE id IN (1, 2);
UPDATE emp SET boss = (SELECT self FROM emp WHERE id = 4), owner = (SELECT self FROM emp WHERE id = 5) WHERE id = 6;
DELETE FROM emp WHERE id IN (4, 5);
SELECT * FROM emp_email_hkey;
-- so are several changes in one transaction
BEGIN;
INSERT INTO emp (id, email) VALUES (8, 'e8');
UPDATE emp SET email = 'e9' WHERE id = 8;
UPDATE emp SET email = NULL WHERE id = 8;
SAVEPOINT s;
UPDATE emp SET email = 'e8' WHERE id = 8;
RELEASE s;
DELETE FROM emp WHERE id = 8;
COMMIT;
SELECT * FROM emp_email_hkey;
DROP TABLE emp CASCADE;
-- the helper answers to triggers only
SELECT holds_rows('acct');	-- fails

-- a key is found, and dropped, when its table was renamed and moved
CREATE SCHEMA hd2;
ALTER TABLE acct RENAME TO account;
ALTER TABLE account SET SCHEMA hd2;
SELECT key_registry('hd2.account', 'email'), key_registry('vip', 'email') AS not_the_root;
INSERT INTO vip VALUES ('on@x');	-- fails: duplicate
SELECT drop_key('hd2.account', 'email');
SELECT to_regclass('acct_email_hkey') IS NULL AS gone;
DROP TABLE hd2.account CASCADE;
DROP SCHEMA hd2;

-- values that change without any trigger firing
CREATE TABLE part (code int, nr int, twice int GENERATED ALWAYS AS (nr * 2) STORED, rest int);
CREATE TABLE part_c () INHERITS (part);
SELECT create_key('part', 'code'), create_key('part', 'twice');
SELECT outcome('ALTER TABLE part ALTER code TYPE bigint USING 1');
SELECT outcome('ALTER TABLE part DROP COLUMN twice');
SELECT :version < 170000
	OR outcome('ALTER TABLE part ALTER twice SET EXPRESSION AS (0)') = 'column "twice" of "hd.part" is part of a hierarchy key' AS refused;
ALTER TABLE part ALTER rest TYPE bigint;
ALTER TABLE part DROP COLUMN rest;
SELECT outcome('ALTER TABLE part SET UNLOGGED');
SELECT outcome('ALTER TABLE part_code_hkey SET UNLOGGED');
CREATE TABLE virt (a int, v int GENERATED ALWAYS AS (a / 2) :kind);
SELECT NOT :'v18' OR outcome('SELECT objects.create_key(''virt'', ''v'')') = 'a virtual generated column cannot be part of a hierarchy key' AS refused;
DROP TABLE part CASCADE;

------------------------------------------------------------------------
-- Classes
------------------------------------------------------------------------
-- removed from its hierarchy by a session that has not loaded the library yet
\c -
ALTER TABLE hd.port ALTER self DROP DEFAULT, NO INHERIT hd.city;	-- fails
SET search_path = hd, public, objects;
SET client_min_messages = warning;
SELECT current_setting('server_version_num')::int AS version \gset
\set SHOW_CONTEXT never
-- a copy is no member of the hierarchy, and is not taken for a former one
CREATE TABLE city_copy (LIKE city INCLUDING ALL);
ALTER TABLE city_copy ADD COLUMN extra int;
DROP TABLE city_copy;
SELECT outcome('ALTER TABLE city ALTER self DROP NOT NULL');
-- constraints that everything rests on (they can be switched off since version 19)
SELECT reference('visit', 'r', 'city');
SELECT :version < 190000
	OR outcome('ALTER TABLE city ALTER CONSTRAINT city_self_identity NOT ENFORCED')
	   = 'constraint "city_self_identity" of "hd.city" must be enforced' AS refused;
SELECT :version < 190000
	OR outcome('ALTER TABLE visit ALTER CONSTRAINT visit_r_scope NOT ENFORCED')
	   = 'constraint "visit_r_scope" of "hd.visit" must be enforced' AS refused;
-- two identities
CREATE TABLE other (o int);
SELECT create_class('other', 'oid2');
SELECT outcome('CREATE TABLE both_of () INHERITS (city, other)');
-- a class that is made a class again
ALTER TABLE visit ADD COLUMN o ref;
SELECT reference('visit', 'o', 'other', checked => false);
ALTER TABLE other DROP COLUMN oid2 CASCADE;
SELECT create_class('other', 'oid2');	-- fails
SELECT unreference('visit', 'o');
SELECT create_class('other', 'oid2');

------------------------------------------------------------------------
-- Actions that a trigger of the user's own prevents
------------------------------------------------------------------------
SELECT unreference('visit', 'r');
SELECT reference('visit', 'r', 'city', on_delete => 'cascade');
CREATE FUNCTION keep() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NULL; END $$;
CREATE TRIGGER keep BEFORE DELETE ON visit FOR EACH ROW EXECUTE FUNCTION keep();
DELETE FROM city WHERE cname = 'Bern';	-- fails
TRUNCATE city;	-- fails
DROP TRIGGER keep ON visit;
DELETE FROM city WHERE cname = 'Bern';
SELECT id FROM visit;

\set ECHO none
SET client_min_messages = error;
DROP SCHEMA hd CASCADE;
DROP ROLE regress_hd_reader, regress_hd_other, regress_hd_third;
