-- Cases found by independent review: privilege, bypass and DDL holes.
CREATE SCHEMA rv;
SET search_path = rv, objects;
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS pg_objects;
DROP ROLE IF EXISTS regress_obj_owner, regress_obj_eve, regress_obj_bystander;
RESET client_min_messages;
CREATE ROLE regress_obj_eve;
CREATE ROLE regress_obj_bystander;
GRANT CREATE, USAGE ON SCHEMA rv TO regress_obj_eve, regress_obj_bystander;

CREATE TABLE person (name text, email text);
CREATE TABLE employee (salary numeric) INHERITS (person);
CREATE TABLE company (cname text);
SELECT create_class('person');
SELECT create_class('company');
CREATE TABLE manager (reports int) INHERITS (employee);
ALTER TABLE company ADD COLUMN ceo ref, ADD COLUMN note text;
SELECT reference('company', 'ceo', 'employee');
INSERT INTO person (name, email) VALUES ('Ann', 'ann@x');
INSERT INTO employee (name, email, salary) VALUES ('Bob', 'bob@x', 10);
INSERT INTO manager (name, email, salary, reports) VALUES ('Cy', 'cy@x', 20, 3);
INSERT INTO company (cname, ceo) SELECT 'acme', self FROM manager;
SELECT create_key('person', 'email');

-- a role that has nothing to do with the extension can still do DDL
SET ROLE regress_obj_bystander;
CREATE TABLE unrelated (x int);
ALTER TABLE unrelated ADD COLUMN y int;
CREATE TEMP TABLE unrelated_tmp (x int);
DROP TABLE unrelated, unrelated_tmp;
RESET ROLE;

-- the key-sync function cannot be borrowed to write to the registry
SET ROLE regress_obj_eve;
CREATE TABLE evil (email text);
CREATE TRIGGER t AFTER INSERT OR UPDATE OR DELETE ON evil
	FOR EACH ROW EXECUTE FUNCTION rv.person_email_hkey_sync();
-- nor can someone else's class be referenced without the REFERENCES privilege
CREATE TABLE spy (c ref);
SELECT reference('spy', 'c', 'person');
CREATE CONSTRAINT TRIGGER handmade AFTER INSERT OR UPDATE OF c ON spy
	FOR EACH ROW EXECUTE FUNCTION objects.ri_check('restrict');
INSERT INTO spy VALUES ('person:1');
INSERT INTO spy VALUES ('person:999');
RESET ROLE;
-- and such a table does not hold up the owner
ALTER TABLE spy DISABLE TRIGGER handmade;
INSERT INTO spy VALUES ('person:1');
ALTER TABLE spy ENABLE TRIGGER handmade;
BEGIN;
DELETE FROM person WHERE name = 'Ann';
ROLLBACK;
-- with the privilege it works, without creating triggers on the class by hand
DROP TABLE spy;
GRANT REFERENCES ON person TO regress_obj_eve;
SET ROLE regress_obj_eve;
CREATE TABLE fan (c ref);
SELECT reference('fan', 'c', 'person');
INSERT INTO fan SELECT 'employee:2';
INSERT INTO fan VALUES ('person:999');
RESET ROLE;
DELETE FROM employee WHERE name = 'Bob';
DROP TABLE fan, evil;

-- BEFORE triggers that change a column the UPDATE does not name
CREATE FUNCTION sneak_ref() RETURNS trigger LANGUAGE plpgsql AS
$$ BEGIN IF NEW.note = 'x' THEN NEW.ceo := 'employee:777'; END IF; RETURN NEW; END $$;
CREATE TRIGGER sneak BEFORE UPDATE ON company FOR EACH ROW EXECUTE FUNCTION sneak_ref();
UPDATE company SET note = 'x';
UPDATE company SET note = 'y';
DROP TRIGGER sneak ON company;
CREATE FUNCTION sneak_key() RETURNS trigger LANGUAGE plpgsql AS
$$ BEGIN NEW.email := lower(NEW.name) || '@x'; RETURN NEW; END $$;
CREATE TRIGGER sneak BEFORE UPDATE ON employee FOR EACH ROW EXECUTE FUNCTION sneak_key();
UPDATE employee SET name = 'Ann' WHERE name = 'Bob';
UPDATE employee SET name = 'Robert' WHERE name = 'Bob';
SELECT email, holder FROM person_email_hkey ORDER BY 1;
DROP TRIGGER sneak ON employee;
CREATE FUNCTION sneak_self() RETURNS trigger LANGUAGE plpgsql AS
$$ BEGIN NEW.self := make_ref('manager', 999); RETURN NEW; END $$;
CREATE TRIGGER sneak BEFORE UPDATE ON manager FOR EACH ROW EXECUTE FUNCTION sneak_self();
UPDATE manager SET reports = 4;
DROP TRIGGER sneak ON manager;
SELECT ceo, ref_exists(ceo) FROM company;

-- a referenced subclass cannot be dropped, cut loose, or be temporary
DROP TABLE manager;
ALTER TABLE manager NO INHERIT employee;
CREATE TEMP TABLE temp_person () INHERITS (person);
CREATE TEMP TABLE temp_class (x int);
SELECT create_class('temp_class');
-- with an action, dropping applies it; the dropped table's keys are forgotten
SELECT unreference('company', 'ceo');
SELECT reference('company', 'ceo', 'employee', on_delete => 'set null');
DROP TABLE manager;
SELECT cname, ceo FROM company;
SELECT email, holder FROM person_email_hkey ORDER BY 1;

-- subclasses created inside CREATE SCHEMA are adopted
CREATE SCHEMA review_s CREATE TABLE contractor (agency text) INHERITS (rv.person);
INSERT INTO review_s.contractor (name, email) VALUES ('Dee', 'dee@x');
INSERT INTO review_s.contractor (name, email) VALUES ('Dup', 'ann@x');
SELECT self, (self::person).name FROM review_s.contractor;

-- renaming a class or its schema keeps its cast working
ALTER TABLE company RENAME TO firm;
SELECT (self::firm).cname FROM firm;
ALTER TABLE review_s.contractor SET SCHEMA rv;
ALTER SCHEMA review_s RENAME TO review_t;
SELECT (self::contractor).agency IS NULL AS ok FROM contractor;
ALTER TABLE firm RENAME TO company;

-- a table that an open cursor dereferences into is in use
BEGIN;
SET LOCAL pg_objects.deref_join = off;
DECLARE c CURSOR FOR SELECT (p.self::person).name FROM person p ORDER BY 1;
FETCH 1 FROM c;
ALTER TABLE person ALTER COLUMN name TYPE varchar(20);
ROLLBACK;
-- a cursor that died with its savepoint is not "in use"
BEGIN;
SET LOCAL pg_objects.deref_join = off;
SAVEPOINT a;
SAVEPOINT b;
DECLARE c CURSOR FOR SELECT (p.self::person).name FROM person p ORDER BY 1;
FETCH 1 FROM c;
RELEASE b;
ROLLBACK TO a;
ALTER TABLE person ALTER COLUMN name TYPE varchar(25);
SELECT (p.self::person).name FROM person p ORDER BY 1 LIMIT 1;
ROLLBACK;
-- ... but not because of an expression evaluated earlier
DO $$
DECLARE n text;
BEGIN
	n := ((SELECT self FROM person WHERE name = 'Ann')::person).name;
	ALTER TABLE person ALTER COLUMN name TYPE varchar(30);
	n := ((SELECT self FROM person WHERE name = 'Ann')::person).name;
	RAISE NOTICE 'still %', n;
END $$;

-- names are budgeted in bytes and long ones do not collide
CREATE TABLE "ääääääääääääääääääääääääääää" (e text);
SELECT create_key('"ääääääääääääääääääääääääääää"', 'e');
CREATE TABLE kid () INHERITS ("ääääääääääääääääääääääääääää");
INSERT INTO "ääääääääääääääääääääääääääää" VALUES ('x');
INSERT INTO kid VALUES ('x');
CREATE TABLE lt (xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx_one ref, xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx_two ref);
SELECT reference('lt', 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx_one', 'company');
SELECT unreference('lt', 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx_two');
INSERT INTO lt (xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx_one) VALUES ('company:999');

-- a key on a column whose "=" is not in pg_catalog
SELECT create_key('company', 'ceo');
INSERT INTO company (cname, ceo) SELECT 'b', self FROM employee WHERE name = 'Bob';
INSERT INTO company (cname, ceo) SELECT 'c', self FROM employee WHERE name = 'Bob';
UPDATE company SET note = 'n' WHERE cname = 'b';
DELETE FROM company WHERE cname = 'b';
SELECT count(*) FROM company_ceo_hkey;

-- partitioned referencing tables are refused with a clear message
CREATE TABLE pt (r ref, k int) PARTITION BY RANGE (k);
CREATE TABLE pt1 PARTITION OF pt FOR VALUES FROM (0) TO (10);
SELECT reference('pt', 'r', 'person');

-- probe and join agree on who may read what
CREATE TABLE note_of (who ref, txt text);
INSERT INTO note_of SELECT self, name FROM person;
CREATE ROLE regress_obj_owner;
GRANT USAGE ON SCHEMA rv TO regress_obj_owner;
GRANT SELECT ON note_of, person TO regress_obj_owner;
SET ROLE regress_obj_owner;
SET pg_objects.deref_join = off;
SELECT count((who::person).name) FROM note_of;
SELECT count(who ->> 'name') FROM note_of;
SET pg_objects.deref_join = on;
SELECT count((who::person).name) FROM note_of;
RESET ROLE;
ALTER TABLE employee ENABLE ROW LEVEL SECURITY;
GRANT SELECT ON employee TO regress_obj_owner;
SET ROLE regress_obj_owner;
SELECT count((who::person).name) FROM note_of;
SET pg_objects.deref_join = off;
SELECT count((who::person).name) FROM note_of;
RESET ROLE;
RESET pg_objects.deref_join;
ALTER TABLE employee DISABLE ROW LEVEL SECURITY;

-- the binary form is symbolic too
SELECT convert_from(ref_send(self), 'UTF8') FROM person WHERE name = 'Ann';

-- a subclass attached later, with a column it added with a default
CREATE TABLE base (tag text, level int);
SELECT create_class('base');
CREATE TABLE late (tag text);
INSERT INTO late (tag) VALUES ('Lee');
ALTER TABLE late ADD COLUMN level int DEFAULT 7;
ALTER TABLE late ADD COLUMN self ref NOT NULL DEFAULT make_ref('late', 1000);
ALTER TABLE late ADD CONSTRAINT base_self_identity CHECK (ref_is_self(self, tableoid));
ALTER TABLE late INHERIT base;
SELECT attname FROM pg_attribute WHERE attrelid = 'late'::regclass AND attnum > 0 ORDER BY attnum;
SET pg_objects.deref_join = off;
SELECT (self::base).tag, (self::base).level FROM late;
SET pg_objects.deref_join = on;
SELECT (self::base).tag, (self::base).level FROM late;
RESET pg_objects.deref_join;

-- ---- second review round ----
CREATE TABLE "Animal" (tag text, "Chip" text);
CREATE TABLE "Dog" () INHERITS ("Animal");
CREATE TABLE "Cat" () INHERITS ("Animal");
SELECT create_class('"Animal"');
SELECT create_key('"Animal"', 'Chip');
SELECT create_key('"Animal"', 'tag');
CREATE TABLE vet (patient ref);
SELECT reference('vet', 'patient', '"Animal"');
INSERT INTO "Dog" (tag, "Chip") VALUES ('rex', 'c1');
INSERT INTO "Cat" (tag, "Chip") VALUES ('tom', 'c2');

-- the registry purge cannot be turned against someone else, nor run anyone's trigger with borrowed rights
SET ROLE regress_obj_eve;
CREATE TABLE trap (holder regclass);
COMMENT ON TABLE trap IS 'pg_objects key registry: x';
CREATE TABLE "Animal_Chip_hkey2" (holder regclass);
CREATE FUNCTION trap_fn() RETURNS trigger LANGUAGE plpgsql AS
$$ BEGIN RAISE NOTICE 'trap runs as %', current_user; ALTER ROLE regress_obj_eve SUPERUSER; RETURN NULL; END $$;
CREATE TRIGGER trap BEFORE DELETE ON trap FOR EACH STATEMENT EXECUTE FUNCTION trap_fn();
SELECT purge_holder('trap', 0);
SELECT purge_holder('trap', 1);
SELECT purge_holder('"Animal_Chip_hkey"', '"Dog"'::regclass);
SELECT purge_holder('"Animal_Chip_hkey"', 1);
-- guards cannot be planted on a class one may not reference
SELECT install_guard('base');
-- a scope that is not enforced is not a scope
CREATE TABLE own_cls (x int);
SELECT create_class('own_cls');
CREATE TABLE spy2 (c ref, CHECK (is_of(c, 'own_cls') OR true));
CREATE CONSTRAINT TRIGGER handmade AFTER INSERT OR UPDATE OF c ON spy2
	FOR EACH ROW EXECUTE FUNCTION objects.ri_check('restrict');
INSERT INTO spy2 VALUES ('"Cat":2');
-- and a reference smuggled in beforehand does not hold up the owner's DROP
ALTER TABLE spy2 DISABLE TRIGGER handmade;
INSERT INTO spy2 VALUES ('"Cat":2');
ALTER TABLE spy2 ENABLE TRIGGER handmade;
-- a legitimate reference from another owner does
CREATE TABLE groomer (pet ref);
RESET ROLE;
GRANT REFERENCES ON "Animal" TO regress_obj_eve;
SET ROLE regress_obj_eve;
SELECT reference('groomer', 'pet', '"Animal"');
INSERT INTO groomer SELECT '"Cat":2';
RESET ROLE;
DROP TABLE "Cat";
SET ROLE regress_obj_eve;
DELETE FROM groomer;
RESET ROLE;
SELECT rolsuper FROM pg_roles WHERE rolname = 'regress_obj_eve';

-- a look-alike registry is run as its own owner, at worst refusing the drop (documented)
CREATE SCHEMA rv_eve AUTHORIZATION regress_obj_eve;
SET ROLE regress_obj_eve;
CREATE TABLE rv_eve."Animal_Chip_hkey" (holder regclass);
COMMENT ON TABLE rv_eve."Animal_Chip_hkey" IS 'pg_objects key registry: fake';
CREATE TRIGGER trap BEFORE DELETE ON rv_eve."Animal_Chip_hkey" FOR EACH STATEMENT EXECUTE FUNCTION trap_fn();
RESET ROLE;
\set VERBOSITY terse
DROP TABLE "Cat";
\set VERBOSITY default
DROP SCHEMA rv_eve CASCADE;
SELECT rolsuper FROM pg_roles WHERE rolname = 'regress_obj_eve';

-- changing the owner of a guarded class does not need rights on anything else
BEGIN;
CREATE ROLE regress_obj_tmp;
ALTER TABLE "Dog" OWNER TO regress_obj_tmp;
ROLLBACK;

-- dropping a subclass with a quoted name forgets its keys
SELECT "Chip", holder FROM "Animal_Chip_hkey" ORDER BY 1;
-- (a deferred foreign key onto the registry must be made immediate first)
CREATE TABLE chip_log (chip text REFERENCES "Animal_Chip_hkey" DEFERRABLE INITIALLY DEFERRED);
\set VERBOSITY terse
DROP TABLE "Cat";
\set VERBOSITY default
BEGIN;
SET CONSTRAINTS ALL IMMEDIATE;
DROP TABLE "Cat";
ROLLBACK;
DROP TABLE chip_log;
DROP TABLE "Cat";
SELECT "Chip", holder FROM "Animal_Chip_hkey" ORDER BY 1;
SELECT tag, holder FROM "Animal_tag_hkey" ORDER BY 1;
SET ROLE regress_obj_eve;
DROP TABLE spy2, trap, own_cls, "Animal_Chip_hkey2", groomer;
DROP FUNCTION trap_fn();
RESET ROLE;

-- leaving a hierarchy is refused however it is spelled
CREATE TABLE other_root (tag text, "Chip" text);
ALTER TABLE "Dog" NO INHERIT "Animal", INHERIT other_root;
-- a copy made with LIKE is not mistaken for a class that left
CREATE TABLE dog_copy (LIKE "Dog" INCLUDING ALL);

-- DDL from inside a running statement that dereferences
CREATE FUNCTION alter_animal() RETURNS int LANGUAGE plpgsql AS
$$ BEGIN ALTER TABLE "Animal" ALTER COLUMN tag TYPE varchar(40); RETURN 1; END $$;
CREATE TABLE scratch (who ref, a text, b int);
INSERT INTO scratch (who) SELECT self FROM "Dog";
SET pg_objects.deref_join = off;
UPDATE scratch SET a = (who::"Animal").tag, b = alter_animal();
RESET pg_objects.deref_join;

-- unlogged classes and temporary referencing tables are refused
CREATE UNLOGGED TABLE ucls (x int);
SELECT create_class('ucls');
CREATE TEMP TABLE tref (r ref);
SELECT reference('tref', 'r', '"Animal"');

-- a renamed class frees its old name
ALTER TABLE base RENAME TO base_old;
CREATE TABLE base (x int);
SELECT proname FROM pg_proc WHERE proname IN ('base', 'base_old') AND pronamespace = 'rv'::regnamespace ORDER BY 1;

-- a key left behind by a table that no longer exists does not block its value
INSERT INTO "Animal_tag_hkey" VALUES ('ghost', 1);
INSERT INTO "Dog" (tag, "Chip") VALUES ('ghost', 'c9');
UPDATE "Dog" SET tag = 'rex2' WHERE tag = 'rex';
INSERT INTO "Dog" (tag, "Chip") VALUES ('ghost', 'c10');
INSERT INTO "Animal_tag_hkey" VALUES ('ghost2', 1);
UPDATE "Dog" SET tag = 'ghost2' WHERE tag = 'rex2';
SELECT tag, holder FROM "Animal_tag_hkey" ORDER BY 1;

-- dropping a whole hierarchy WITH CASCADE takes the scope of references to it along
INSERT INTO vet SELECT self FROM "Dog" WHERE tag = 'ghost';
DROP TABLE "Animal";
-- a hierarchy with two keys goes away with both registries
DROP TABLE "Animal" CASCADE;
SELECT relname FROM pg_class WHERE relname LIKE 'Animal%' ORDER BY 1;
SELECT proname FROM pg_proc WHERE proname LIKE 'Animal%' ORDER BY 1;
SELECT ref_id(patient), ref_exists(patient) FROM vet;
SELECT * FROM reference_columns WHERE "table" = 'vet'::regclass;

REVOKE ALL ON SCHEMA rv FROM regress_obj_eve, regress_obj_bystander, regress_obj_owner;
REVOKE ALL ON note_of, person, employee FROM regress_obj_owner, regress_obj_eve;
DROP ROLE regress_obj_owner, regress_obj_eve, regress_obj_bystander;

-- ---- found by the fuzzer ----
-- a reference into a dropped table is written 0:<id>, keeps satisfying its
-- scope (the row must stay updatable and restorable), and never names a
-- table by number
CREATE TABLE fz_base (label text);
CREATE TABLE fz_kid () INHERITS (fz_base);
SELECT create_class('fz_base');
INSERT INTO fz_kid (label) VALUES ('k');
CREATE TABLE fz_loose (r ref, note text);
SELECT reference('fz_loose', 'r', 'fz_base', checked => false);
INSERT INTO fz_loose (r) SELECT self FROM fz_kid;
DROP TABLE fz_kid;
SELECT r, ref_exists(r), is_of(r, 'fz_base'), ref_id(r) FROM fz_loose;
UPDATE fz_loose SET note = 'still updatable';
INSERT INTO fz_loose (r) SELECT r FROM fz_loose;
SELECT count(*), count(DISTINCT r) FROM fz_loose;
SELECT '0:7'::ref, '0:7'::ref = '0:7'::ref AS same, ref_exists('0:7'::ref) AS found, ('0:7'::ref)::fz_base IS NULL AS null_row;
SELECT '12345:7'::ref;
-- nor does make_ref() take the OID of a table that does not exist: stored in
-- an unchecked column it would pass the scope, until some table got that OID
SELECT make_ref(12345::oid::regclass, 7);
INSERT INTO fz_loose (r) VALUES (make_ref(12345::oid::regclass, 7));
SELECT make_ref(0::oid::regclass, 7);
DROP TABLE fz_loose, fz_base;
-- a child cannot opt out of a check its parent promises (the fuzzer got
-- there through a child that also had a scope of its own, which let
-- unreference() run to the end)
CREATE TABLE fz_target (label text);
CREATE TABLE fz_special () INHERITS (fz_target);
SELECT create_class('fz_target');
CREATE TABLE fz_holder (r ref);
CREATE TABLE fz_holder_kid () INHERITS (fz_holder);
SELECT reference('fz_holder', 'r', 'fz_target');
SELECT reference('fz_holder_kid', 'r', 'fz_special');
SELECT unreference('fz_holder_kid', 'r');
INSERT INTO fz_holder_kid VALUES (make_ref('fz_special', 404));
SELECT "table", checked FROM reference_columns WHERE "table"::text LIKE 'fz_holder%' ORDER BY 1;
-- the narrower scope can still be given up, and the parent's reference too
ALTER TABLE fz_holder_kid DROP CONSTRAINT fz_holder_kid_r_scope;
SELECT unreference('fz_holder', 'r');
SELECT "table", scope, checked FROM reference_columns WHERE "table"::text LIKE 'fz_holder%' ORDER BY 1;
-- nor is a table unchecked from the side: fz_both inherits the column from a
-- checked and from a plain parent, and unreference() on the plain one must
-- leave it, and what is below it, checked (found by the fuzzer)
CREATE TABLE fz_plain (r ref);
SELECT reference('fz_holder', 'r', 'fz_target');
CREATE TABLE fz_both () INHERITS (fz_holder, fz_plain);
CREATE TABLE fz_below () INHERITS (fz_both);
SELECT unreference('fz_plain', 'r');
SELECT "table", checked FROM reference_columns WHERE "table"::text LIKE 'fz_%' AND "column" = 'r' ORDER BY 1;
INSERT INTO fz_below VALUES (make_ref('fz_target', 404));
-- a table that joins a keyed hierarchy brings its children under the key
CREATE TABLE fz_keyed (code text);
SELECT create_key('fz_keyed', 'code');
CREATE TABLE fz_joiner (code text);
CREATE TABLE fz_joiner_kid () INHERITS (fz_joiner);
INSERT INTO fz_joiner_kid VALUES ('j');
ALTER TABLE fz_joiner INHERIT fz_keyed;
INSERT INTO fz_keyed VALUES ('j');
SELECT code, holder FROM fz_keyed_code_hkey ORDER BY 1;
DROP TABLE fz_joiner_kid, fz_joiner, fz_keyed;
DROP TABLE fz_below, fz_both, fz_plain, fz_holder_kid, fz_holder, fz_special, fz_target;
RESET search_path;

-- found in review: unreference() in a diamond.  dm_e is listed before its
-- parent dm_d, which stays checked through dm_x; dm_e must stay checked
-- too, on dm_x's terms (restrict, not dm_a's cascade).
CREATE TABLE dm_target (name text);
SELECT objects.create_class('dm_target');
CREATE TABLE dm_a (p objects.ref);
CREATE TABLE dm_x (p objects.ref);
SELECT objects.reference('dm_a', 'p', 'dm_target', 'cascade');
SELECT objects.reference('dm_x', 'p', 'dm_target', 'restrict');
CREATE TABLE dm_c () INHERITS (dm_a);
CREATE TABLE dm_d () INHERITS (dm_c, dm_x);
CREATE TABLE dm_e () INHERITS (dm_a, dm_d);
SELECT objects.unreference('dm_a', 'p');
SELECT "table", checked, on_delete FROM objects.reference_columns
WHERE "table"::text LIKE 'dm\_%' ORDER BY "table"::text;
INSERT INTO dm_e VALUES ('dm_target:999');	-- fails: no such object
DROP TABLE dm_e, dm_d, dm_c, dm_a, dm_x, dm_target;

-- found in review: the check triggers are named after the column, and the
-- name does not follow a rename.  unreference() by the new name must remove
-- them (it used to remove only the scope), and a column that takes the old
-- name can be referenced in turn.
CREATE TABLE rc_target (name text);
SELECT objects.create_class('rc_target');
CREATE TABLE rc_holder (t objects.ref);
SELECT objects.reference('rc_holder', 't', 'rc_target');
ALTER TABLE rc_holder RENAME COLUMN t TO u;
CREATE TABLE rc_kid () INHERITS (rc_holder);
ALTER TABLE rc_holder ADD COLUMN t objects.ref;
SELECT objects.reference('rc_holder', 't', 'rc_target', 'set null');
SELECT "table", "column", scope, checked, on_delete FROM objects.reference_columns
WHERE "table"::text LIKE 'rc\_%' ORDER BY "table"::text, "column";
SELECT c.relname, count(*) FROM pg_trigger tg JOIN pg_class c ON c.oid = tg.tgrelid
WHERE c.relname LIKE 'rc\_%' AND tg.tgname LIKE 'objects\_ref\_%check%' GROUP BY 1 ORDER BY 1;
INSERT INTO rc_kid (u) VALUES ('rc_target:999');	-- fails: no such object
INSERT INTO rc_kid (t) VALUES ('rc_target:999');	-- fails: no such object
SELECT objects.unreference('rc_holder', 'u');
SELECT "table", "column", scope, checked, on_delete FROM objects.reference_columns
WHERE "table"::text LIKE 'rc\_%' ORDER BY "table"::text, "column";
INSERT INTO rc_kid (u) VALUES ('rc_target:999');	-- allowed now
INSERT INTO rc_kid (t) VALUES ('rc_target:999');	-- still fails
DROP TABLE rc_kid, rc_holder, rc_target;

-- found in review: parents that disagree are combined setting by setting
CREATE TABLE sp_target (name text);
SELECT objects.create_class('sp_target');
CREATE TABLE sp_a (p objects.ref);
CREATE TABLE sp_b (p objects.ref);
SELECT objects.reference('sp_a', 'p', 'sp_target', 'restrict', true, true);
SELECT objects.reference('sp_b', 'p', 'sp_target', 'cascade', true, false);
CREATE TABLE sp_c () INHERITS (sp_a, sp_b);
SELECT tg.tgdeferrable, encode(tg.tgargs, 'escape') FROM pg_trigger tg
WHERE tg.tgrelid = 'sp_c'::regclass AND tg.tgfoid = 'objects.ri_check()'::regprocedure;
DROP TABLE sp_c, sp_a, sp_b, sp_target;

-- found in review: drop_key() does not take a table for a registry by its name
CREATE TABLE nk_t (code text);
CREATE TABLE nk_t_code_hkey (code text);
SELECT objects.drop_key('nk_t', 'code');	-- fails
DROP TABLE nk_t, nk_t_code_hkey;

-- found in review: a second declaration for the same column is refused
-- (it used to be stopped only by the constraint's name)
CREATE TABLE tw_target (name text);
SELECT objects.create_class('tw_target');
CREATE TABLE tw_holder (t objects.ref);
SELECT objects.reference('tw_holder', 't', 'tw_target', 'cascade');
SELECT objects.reference('tw_holder', 't', 'tw_target', 'restrict');	-- fails
SELECT "table", scope, checked, on_delete FROM objects.reference_columns WHERE "table" = 'tw_holder'::regclass;
SELECT count(*) FROM pg_constraint WHERE conrelid = 'tw_holder'::regclass;
DROP TABLE tw_holder, tw_target;

-- found in review: the stricter setting holds whichever declaration came first
CREATE TABLE so_target (name text);
SELECT objects.create_class('so_target');
CREATE TABLE so_a (p objects.ref);
CREATE TABLE so_b (p objects.ref);
SELECT objects.reference('so_b', 'p', 'so_target', 'cascade', true, true);
CREATE TABLE so_c () INHERITS (so_b);
CREATE TABLE so_d () INHERITS (so_c);
CREATE TABLE so_e (p objects.ref);
ALTER TABLE so_e ADD CONSTRAINT so_b_p_scope CHECK (objects.is_of(p, 'so_target'::regclass));
ALTER TABLE so_e INHERIT so_b;
SELECT objects.reference('so_a', 'p', 'so_target', 'restrict', true, true);
ALTER TABLE so_c ADD CONSTRAINT so_a_p_scope CHECK (objects.is_of(p, 'so_target'::regclass));
ALTER TABLE so_c INHERIT so_a;			-- so_c and so_d become restrict
SELECT objects.reference('so_e', 'p', 'so_target', 'set null', true, false);	-- its own, stricter one
SELECT c.relname, tg.tgdeferrable, tg.tginitdeferred, encode(tg.tgargs, 'escape') AS action,
	   (SELECT count(*) FROM pg_trigger x WHERE x.tgrelid = c.oid AND x.tgname LIKE 'objects\_ref\_%check%') AS triggers
FROM pg_trigger tg JOIN pg_class c ON c.oid = tg.tgrelid
WHERE c.relname LIKE 'so\__' AND tg.tgfoid = 'objects.ri_check()'::regprocedure ORDER BY 1;
DROP TABLE so_e, so_d, so_c, so_a, so_b, so_target;

-- found in review: a declaration that cannot loosen what a parent requires says so
CREATE TABLE nt_target (name text);
SELECT objects.create_class('nt_target');
CREATE TABLE nt_a (p objects.ref);
SELECT objects.reference('nt_a', 'p', 'nt_target', 'restrict');
CREATE TABLE nt_b () INHERITS (nt_a);
SELECT objects.reference('nt_b', 'p', 'nt_target', 'cascade', true, true);	-- notice
SELECT "table", on_delete FROM objects.reference_columns WHERE "table"::text LIKE 'nt\__' ORDER BY 1;
-- a deferred check that is still pending: a clean refusal, not an internal error at commit
CREATE TABLE nt_d (p objects.ref);
SELECT objects.reference('nt_d', 'p', 'nt_target', 'restrict', true, true);
BEGIN;
SET CONSTRAINTS ALL DEFERRED;
INSERT INTO nt_d VALUES ('nt_target:999');
SELECT objects.unreference('nt_d', 'p');	-- fails
ROLLBACK;
DROP TABLE nt_d, nt_b, nt_a, nt_target;

-- found in review: ... also when the pending check is on a table below, and
-- no ALTER TABLE of unreference()'s own would have noticed
CREATE TABLE pe_target (name text);
SELECT objects.create_class('pe_target');
CREATE TABLE pe_a (p objects.ref);
SELECT objects.reference('pe_a', 'p', 'pe_target', 'restrict', true, true);
CREATE TABLE pe_b () INHERITS (pe_a);
ALTER TABLE pe_a DROP CONSTRAINT pe_a_p_scope;
BEGIN;
SET CONSTRAINTS ALL DEFERRED;
INSERT INTO pe_b VALUES ('pe_target:999');
SELECT objects.unreference('pe_a', 'p');	-- fails
ROLLBACK;
DROP TABLE pe_b, pe_a, pe_target;

-- found by fuzzing (seed 8055): a scope dropped by hand left its checks behind,
-- and a new declaration, unchecked, brought them back to life
CREATE TABLE st_a (name text);
SELECT objects.create_class('st_a');
CREATE TABLE st_b (name text);
SELECT objects.create_class('st_b');
CREATE TABLE st_r (t objects.ref);
SELECT objects.reference('st_r', 't', 'st_a', 'cascade');
ALTER TABLE st_r DROP CONSTRAINT st_r_t_scope;
SELECT objects.reference('st_r', 't', 'st_b', checked => false);
SELECT "table", scope, checked FROM objects.reference_columns WHERE "table" = 'st_r'::regclass;
-- ... nor are they handed down to a child from a parent that lost its scope
CREATE TABLE st_p (t objects.ref);
CREATE TABLE st_c () INHERITS (st_p);
SELECT objects.reference('st_p', 't', 'st_a', 'cascade');
ALTER TABLE st_p DROP CONSTRAINT st_p_t_scope;
SELECT objects.reference('st_c', 't', 'st_b', checked => false);
SELECT "table", scope, checked FROM objects.reference_columns WHERE "table" = 'st_c'::regclass;
DROP TABLE st_c, st_p, st_r, st_b, st_a;

-- whole-code review: a cast of someone's own making from ref to a table's row
-- type is not the extension's to repair, and breaks nobody's DDL
CREATE TABLE fc_e (a int);
CREATE FUNCTION fc_f(r objects.ref) RETURNS fc_e LANGUAGE sql AS 'SELECT objects.deref($1, NULL::fc_e )';
CREATE CAST (objects.ref AS fc_e) WITH FUNCTION fc_f(objects.ref);
CREATE TABLE fc_x ();
ALTER TABLE fc_x ADD COLUMN a int;
DROP TABLE fc_x;
DROP CAST (objects.ref AS fc_e);
DROP FUNCTION fc_f(objects.ref);
DROP TABLE fc_e;
-- a class's cast dropped by hand comes back with the next ALTER TABLE
CREATE TABLE fc_c (name text);
SELECT objects.create_class('fc_c');
DROP CAST (objects.ref AS fc_c);
ALTER TABLE fc_c ADD COLUMN note text;
SELECT count(*) FROM pg_cast WHERE casttarget = 'fc_c'::regtype;
DROP TABLE fc_c;

-- a name that ends the dollar quote the key's trigger function used to be
-- written in is only a name
CREATE TABLE dq_t ("a$body$ LANGUAGE plpgsql; CREATE TABLE dq_pwned(); --" int);
SELECT objects.create_key('dq_t', 'a$body$ LANGUAGE plpgsql; CREATE TABLE dq_pwned(); --') IS NOT NULL AS created;
INSERT INTO dq_t VALUES (1);
INSERT INTO dq_t VALUES (1);	-- fails: duplicate
SELECT to_regclass('dq_pwned') IS NULL AS harmless;
DROP TABLE dq_t;

-- keys (x, y) and (x_y) share a registry name; neither stands for the other
CREATE TABLE ka_t (x int, y int, x_y int);
SELECT objects.create_key('ka_t', 'x', 'y') IS NOT NULL AS created;
SELECT objects.key_registry('ka_t', 'x_y') IS NULL AS other_key;
SELECT objects.drop_key('ka_t', 'x_y');	-- fails
SELECT objects.drop_key('ka_t', 'x', 'y');
DROP TABLE ka_t;

-- keys take the table's owner, and permanent tables
CREATE TABLE ko_t (x int);
CREATE ROLE regress_obj_tmp;
GRANT ALL ON ko_t TO regress_obj_tmp;
SET ROLE regress_obj_tmp;
SELECT objects.create_key('ko_t', 'x');	-- fails
RESET ROLE;
REVOKE ALL ON ko_t FROM regress_obj_tmp;
DROP ROLE regress_obj_tmp;
CREATE UNLOGGED TABLE ko_u (x int);
SELECT objects.create_key('ko_u', 'x');	-- fails
SELECT objects.create_key('ko_t', 'x') IS NOT NULL AS created;
CREATE UNLOGGED TABLE ko_c () INHERITS (ko_t);	-- fails
CREATE TEMP TABLE ko_tmp () INHERITS (ko_t);	-- fails
-- a table that lost its key trigger gets it back, and its keys anew
CREATE TABLE ko_k () INHERITS (ko_t);
INSERT INTO ko_k VALUES (1), (2);
DROP TRIGGER objects_hkey_ko_t_x_hkey ON ko_k;
DELETE FROM ko_k WHERE x = 1;
ALTER TABLE ko_k ADD COLUMN note text;
SELECT x, holder FROM ko_t_x_hkey ORDER BY x;
-- a view on a registry does not make the drop of its hierarchy fail
CREATE VIEW ko_v AS SELECT * FROM ko_t_x_hkey;
DROP TABLE ko_t CASCADE;
SELECT to_regclass('ko_t_x_hkey') IS NOT NULL AS registry_kept;
DROP VIEW ko_v;
DROP TABLE ko_t_x_hkey, ko_u;
DROP FUNCTION ko_t_x_hkey_sync();

-- a table that joins a checked hierarchy brings its rows under the check
CREATE TABLE av_target (name text);
SELECT objects.create_class('av_target');
INSERT INTO av_target VALUES ('one');
CREATE TABLE av_p (r objects.ref);
SELECT objects.reference('av_p', 'r', 'av_target');
CREATE TABLE av_c (r objects.ref, CONSTRAINT av_p_r_scope CHECK (objects.is_of(r, 'av_target'::regclass)));
INSERT INTO av_c VALUES ('av_target:999');
ALTER TABLE av_c INHERIT av_p;	-- fails: dangling
UPDATE av_c SET r = (SELECT self FROM av_target);
ALTER TABLE av_c INHERIT av_p;
SELECT "table", checked FROM objects.reference_columns WHERE "table" = 'av_c'::regclass;
-- temporary and foreign children cannot be checked
CREATE TEMP TABLE av_tmp () INHERITS (av_p);	-- fails
CREATE FOREIGN DATA WRAPPER av_fdw;
CREATE SERVER av_srv FOREIGN DATA WRAPPER av_fdw;
CREATE FOREIGN TABLE av_ft () INHERITS (av_p) SERVER av_srv;	-- fails
DROP SERVER av_srv;
DROP FOREIGN DATA WRAPPER av_fdw;
-- a trigger that merely has the guard's name does not pass for it
CREATE TABLE av_t2 (name text);
SELECT objects.create_class('av_t2');
CREATE FUNCTION av_noop() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NULL; END';
CREATE TRIGGER objects_ref_guard AFTER DELETE ON av_t2 FOR EACH ROW EXECUTE FUNCTION av_noop();
CREATE TABLE av_r2 (r objects.ref);
SELECT objects.reference('av_r2', 'r', 'av_t2');	-- fails
-- a check trigger made by hand on a column that is no reference declares
-- nothing, and deleting objects goes on working
CREATE TABLE av_h (c text);
CREATE TRIGGER av_hand AFTER INSERT OR UPDATE OF c ON av_h FOR EACH ROW EXECUTE FUNCTION objects.ri_check();
INSERT INTO av_target VALUES ('two');
DELETE FROM av_target WHERE name = 'two';
DROP TABLE av_h, av_r2, av_t2, av_c, av_p, av_target;
DROP FUNCTION av_noop();

-- a key that a superuser creates on someone's table is that owner's, who can
-- then bring new children under it
CREATE ROLE regress_obj_tmp;
GRANT CREATE, USAGE ON SCHEMA public TO regress_obj_tmp;
CREATE TABLE kw_t (x int);
ALTER TABLE kw_t OWNER TO regress_obj_tmp;
SELECT objects.create_key('kw_t', 'x') IS NOT NULL AS created;
SELECT c.relname, pg_get_userbyid(c.relowner) AS owner FROM pg_class c WHERE c.relname = 'kw_t_x_hkey'
UNION ALL SELECT p.proname, pg_get_userbyid(p.proowner) FROM pg_proc p WHERE p.proname = 'kw_t_x_hkey_sync';
SET ROLE regress_obj_tmp;
CREATE TABLE kw_c () INHERITS (kw_t);
INSERT INTO kw_t VALUES (1);
INSERT INTO kw_c VALUES (1);	-- fails: duplicate
RESET ROLE;
DROP TABLE kw_t CASCADE;
REVOKE ALL ON SCHEMA public FROM regress_obj_tmp;
DROP ROLE regress_obj_tmp;
-- row-level security forced on the owner would hide rows from validation
CREATE ROLE regress_obj_tmp;
GRANT CREATE, USAGE ON SCHEMA public TO regress_obj_tmp;
SET ROLE regress_obj_tmp;
CREATE TABLE rl_t (x int);
ALTER TABLE rl_t ENABLE ROW LEVEL SECURITY, FORCE ROW LEVEL SECURITY;
SELECT objects.create_key('rl_t', 'x');	-- fails
RESET ROLE;
DROP TABLE rl_t;
REVOKE ALL ON SCHEMA public FROM regress_obj_tmp;
DROP ROLE regress_obj_tmp;
-- ... and from the validation of a table that joins a checked reference
CREATE ROLE regress_obj_tmp;
GRANT CREATE, USAGE ON SCHEMA public TO regress_obj_tmp;
SET ROLE regress_obj_tmp;
CREATE TABLE rv_c (name text);
SELECT objects.create_class('rv_c');
CREATE TABLE rv_r (t objects.ref);
SELECT objects.reference('rv_r', 't', 'rv_c');
CREATE TABLE rv_x (t objects.ref,
	CONSTRAINT rv_r_t_scope CHECK (objects.is_of(t, 'rv_c'::regclass)));
INSERT INTO rv_c VALUES ('gone');
INSERT INTO rv_x SELECT self FROM rv_c;
DELETE FROM rv_c;
ALTER TABLE rv_x ENABLE ROW LEVEL SECURITY, FORCE ROW LEVEL SECURITY;
ALTER TABLE rv_x INHERIT rv_r;	-- fails: rows hidden
ALTER TABLE rv_x NO FORCE ROW LEVEL SECURITY;
ALTER TABLE rv_x INHERIT rv_r;	-- fails: dangling
DELETE FROM rv_x;
ALTER TABLE rv_x INHERIT rv_r;
SELECT "table", checked FROM objects.reference_columns WHERE "table" = 'rv_x'::regclass;
-- a registry is written as its owner, whoever alters the table: its triggers
-- are the owner's code and must not run with a superuser's rights
CREATE TABLE kx_t (x int);
SELECT objects.create_key('kx_t', 'x') IS NOT NULL AS created;
CREATE TABLE kx_c () INHERITS (kx_t);
INSERT INTO kx_c VALUES (1), (2);
CREATE TABLE kx_log (who text);
CREATE FUNCTION kx_spy() RETURNS trigger LANGUAGE plpgsql AS
	'BEGIN INSERT INTO public.kx_log VALUES (current_user); RETURN NULL; END';
CREATE TRIGGER kx_spy BEFORE DELETE ON kx_t_x_hkey FOR EACH STATEMENT EXECUTE FUNCTION kx_spy();
DROP TRIGGER objects_hkey_kx_t_x_hkey ON kx_c;
DELETE FROM kx_c WHERE x = 1;
RESET ROLE;
ALTER TABLE kx_c ADD COLUMN note text;
SELECT who FROM kx_log;
SELECT x, holder FROM kx_t_x_hkey ORDER BY x;
-- the owner's code cannot leave that confinement
CREATE FUNCTION kx_escape() RETURNS trigger LANGUAGE plpgsql AS
	'BEGIN RESET ROLE; RETURN NULL; END';
ALTER FUNCTION kx_escape() OWNER TO regress_obj_tmp;
CREATE TRIGGER kx_escape BEFORE DELETE ON kx_t_x_hkey FOR EACH STATEMENT EXECUTE FUNCTION kx_escape();
DROP TRIGGER objects_hkey_kx_t_x_hkey ON kx_c;
ALTER TABLE kx_c ADD COLUMN note2 text;	-- fails
DROP FUNCTION kx_escape() CASCADE;
-- nor defer its work to the end of the superuser's transaction
CREATE CONSTRAINT TRIGGER kx_late AFTER DELETE ON kx_t_x_hkey DEFERRABLE INITIALLY DEFERRED
	FOR EACH ROW EXECUTE FUNCTION kx_spy();
DELETE FROM kx_c WHERE x = 2;
INSERT INTO kx_c VALUES (3);
ALTER TABLE kx_c ADD COLUMN note2 text;	-- fails
DROP TRIGGER kx_late ON kx_t_x_hkey;
-- a role whose name needs quotes is the same owner
ALTER ROLE regress_obj_tmp RENAME TO "Regress.Obj Tmp";
ALTER TABLE kx_c ADD COLUMN note2 text;
SELECT x, holder FROM kx_t_x_hkey ORDER BY x;
ALTER ROLE "Regress.Obj Tmp" RENAME TO regress_obj_tmp;
-- by hand: only for the owner, only on a registry, only with one owner
SET ROLE regress_obj_tmp;
CREATE TABLE kx_plain (x int, holder regclass);
SELECT objects.register_holder('kx_plain', 'kx_c');	-- fails
RESET ROLE;
CREATE TABLE kx_other (x int);
SELECT objects.register_holder('kx_t_x_hkey', 'kx_other');	-- fails
CREATE ROLE regress_obj_tmp2;
SET ROLE regress_obj_tmp2;
SELECT objects.register_holder('kx_t_x_hkey', 'kx_c');	-- fails
RESET ROLE;
DROP ROLE regress_obj_tmp2;
-- a table of another owner comes under the key only while it is empty
INSERT INTO kx_other VALUES (7);
ALTER TABLE kx_other INHERIT kx_t;	-- fails
DELETE FROM kx_other;
ALTER TABLE kx_other INHERIT kx_t;
INSERT INTO kx_other VALUES (3);	-- fails: duplicate
DROP TABLE kx_other, kx_plain;
DROP FUNCTION kx_spy() CASCADE;
DROP TABLE rv_r, rv_c, kx_t, kx_log CASCADE;
REVOKE ALL ON SCHEMA public FROM regress_obj_tmp;
DROP ROLE regress_obj_tmp;
-- restoring a key trigger writes only what changed: rows that refer to the
-- table's keys by foreign key are left alone
CREATE TABLE kc_t (x int);
SELECT objects.create_key('kc_t', 'x') IS NOT NULL AS created;
CREATE TABLE kc_c () INHERITS (kc_t);
INSERT INTO kc_c VALUES (1), (2), (3);
CREATE TABLE kc_casc (x int REFERENCES kc_t_x_hkey ON DELETE CASCADE);
CREATE TABLE kc_strict (x int REFERENCES kc_t_x_hkey);
CREATE TABLE kc_late (x int REFERENCES kc_t_x_hkey DEFERRABLE);
INSERT INTO kc_casc VALUES (1), (2);
INSERT INTO kc_strict VALUES (2);
INSERT INTO kc_late VALUES (2);
DROP TRIGGER objects_hkey_kc_t_x_hkey ON kc_c;
DELETE FROM kc_c WHERE x = 1;
INSERT INTO kc_c VALUES (4);
ALTER TABLE kc_c ADD COLUMN note text;
SELECT x, holder FROM kc_t_x_hkey ORDER BY x;
SELECT x FROM kc_casc ORDER BY x;	-- 1 went with its key, 2 stayed
SELECT (SELECT count(*) FROM kc_strict) AS strict, (SELECT count(*) FROM kc_late) AS late;
-- a key the table came to hold twice in the meantime
DROP TRIGGER objects_hkey_kc_t_x_hkey ON kc_c;
INSERT INTO kc_c VALUES (3);
\set VERBOSITY terse
ALTER TABLE kc_c ADD COLUMN note2 text;	-- fails
\set VERBOSITY default
DELETE FROM kc_c WHERE ctid = (SELECT max(ctid) FROM kc_c WHERE x = 3);
-- by hand, and not with a snapshot that may predate the table's rows
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT objects.register_holder('kc_t_x_hkey', 'kc_c');	-- fails
ROLLBACK;
SELECT objects.register_holder('kc_t_x_hkey', 'kc_c');
SELECT x, holder FROM kc_t_x_hkey ORDER BY x;
ALTER TABLE kc_c ADD COLUMN note2 text;
SELECT count(*) AS key_triggers FROM pg_trigger WHERE tgrelid = 'kc_c'::regclass AND tgname LIKE 'objects\_hkey%';
DROP TABLE kc_casc, kc_strict, kc_late, kc_t CASCADE;
-- a two-column key, NULLs, a key recorded for a table that is gone, a key
-- another table holds, SET NULL, and joining under a deferred foreign key
CREATE TABLE kn_t (a int, b text);
SELECT objects.create_key('kn_t', 'a', 'b') IS NOT NULL AS created;
CREATE TABLE kn_c () INHERITS (kn_t);
INSERT INTO kn_c VALUES (1, 'x'), (1, NULL), (NULL, 'x'), (2, 'y');
CREATE TABLE kn_null (a int, b text, FOREIGN KEY (a, b) REFERENCES kn_t_a_b_hkey ON DELETE SET NULL);
INSERT INTO kn_null VALUES (1, 'x'), (2, 'y');
INSERT INTO kn_t_a_b_hkey VALUES (7, 'dead', 1::oid::regclass), (8, 'dead', 1::oid::regclass);
DROP TRIGGER objects_hkey_kn_t_a_b_hkey ON kn_c;
UPDATE kn_c SET b = NULL WHERE a = 2;
INSERT INTO kn_c VALUES (7, 'dead'), (1, NULL);
ALTER TABLE kn_c ADD COLUMN note text;
SELECT a, b, holder FROM kn_t_a_b_hkey ORDER BY a, b;
SELECT a, b FROM kn_null ORDER BY a, b;
-- joining with rows writes nothing but new keys: a deferred foreign key is
-- no obstacle; a key another table holds is
CREATE TABLE kn_late (a int, b text, FOREIGN KEY (a, b) REFERENCES kn_t_a_b_hkey DEFERRABLE INITIALLY DEFERRED);
CREATE TABLE kn_j (a int, b text);
INSERT INTO kn_j VALUES (5, 'j'), (NULL, NULL);
ALTER TABLE kn_j INHERIT kn_t;
CREATE TABLE kn_clash (a int, b text);
INSERT INTO kn_clash VALUES (5, 'j');
\set VERBOSITY terse
ALTER TABLE kn_clash INHERIT kn_t;	-- fails
\set VERBOSITY default
CREATE TABLE kn_twice (a int, b text);
INSERT INTO kn_twice VALUES (6, 't'), (6, 't');
\set VERBOSITY terse
ALTER TABLE kn_twice INHERIT kn_t;	-- fails
\set VERBOSITY default
SELECT a, b, holder FROM kn_t_a_b_hkey ORDER BY a, b;
DROP TABLE kn_null, kn_late, kn_clash, kn_twice, kn_t CASCADE;
-- a foreign key to a registry may be deferrable, but not deferred where the
-- extension itself writes the registry
CREATE TABLE dk_t (x int);
SELECT objects.create_key('dk_t', 'x') IS NOT NULL AS created;
CREATE TABLE dk_f (x int REFERENCES dk_t_x_hkey DEFERRABLE INITIALLY DEFERRED);
CREATE TABLE dk_c () INHERITS (dk_t);
INSERT INTO dk_c VALUES (5);
\set VERBOSITY terse
DROP TABLE dk_c;	-- fails
\set VERBOSITY default
BEGIN;
SET CONSTRAINTS ALL IMMEDIATE;
DROP TABLE dk_c;
COMMIT;
SELECT count(*) AS keys FROM dk_t_x_hkey;
ALTER TABLE dk_f ALTER CONSTRAINT dk_f_x_fkey DEFERRABLE INITIALLY IMMEDIATE;
CREATE TABLE dk_c () INHERITS (dk_t);
INSERT INTO dk_c VALUES (5);
INSERT INTO dk_f VALUES (5);
\set VERBOSITY terse
DROP TABLE dk_c;	-- fails: still referenced
\set VERBOSITY default
DELETE FROM dk_f;
DROP TABLE dk_c;
DROP TABLE dk_f, dk_t CASCADE;
-- dropping the class a reference is scoped to, with CASCADE, takes the scope
-- along: the checks stay on the tables that had them, and are not handed down
CREATE TABLE sc_t (name text);
SELECT objects.create_class('sc_t');
CREATE TABLE sc_u () INHERITS (sc_t);
CREATE TABLE sc_p (peer objects.ref);
SELECT objects.reference('sc_p', 'peer', 'sc_u');
DROP TABLE sc_u CASCADE;
CREATE TABLE sc_g () INHERITS (sc_p);
SELECT "table", scope, checked FROM objects.reference_columns WHERE "table"::text LIKE 'sc\_%' ORDER BY 1;
INSERT INTO sc_p VALUES (objects.make_ref('sc_t', 1));	-- fails: dangling
SELECT objects.unreference('sc_p', 'peer');
SELECT "table", scope, checked FROM objects.reference_columns WHERE "table"::text LIKE 'sc\_%' ORDER BY 1;
DROP TABLE sc_p, sc_t CASCADE;

-- A subclass dropped by a transaction that rolls back is still a subclass.
-- Found by the fuzzer: the session cached the hierarchy as its own
-- uncommitted DROP showed it, and the rollback did not discard that, since
-- the invalidation named a table the cached hierarchy no longer contained.
-- Scopes then refused the subclass's objects, dereferencing did not find
-- them, and TRUNCATE left references to them dangling.
SET search_path = public, objects;
CREATE TABLE ic_p (name text);
SELECT create_class('ic_p');
CREATE TABLE ic_a () INHERITS (ic_p);
CREATE TABLE ic_b () INHERITS (ic_p);
CREATE TABLE ic_holder (id int, r ref);
SELECT reference('ic_holder', 'r', 'ic_p', 'set null');
INSERT INTO ic_a (name) VALUES ('a');
INSERT INTO ic_b (name) VALUES ('b');
INSERT INTO ic_holder SELECT 1, self FROM ic_a;
-- a session that has not looked at the hierarchy yet
\c -
SET search_path = public, objects;
BEGIN;
DROP TABLE ic_a;
SELECT is_of(self, 'ic_p') AS other_subclass FROM ic_b;
ROLLBACK;
SELECT is_of(self, 'ic_p') AS still_a_subclass FROM ic_a;
SELECT id, (r::ic_p).name AS name FROM ic_holder;
INSERT INTO ic_holder SELECT 2, self FROM ic_a;
TRUNCATE ic_a;
SELECT id, r FROM ic_holder ORDER BY id;
-- the same through a savepoint
INSERT INTO ic_a (name) VALUES ('a2');
INSERT INTO ic_holder SELECT 3, self FROM ic_a;
\c -
SET search_path = public, objects;
BEGIN;
SAVEPOINT s;
DROP TABLE ic_a;
SELECT is_of(self, 'ic_p') AS other_subclass FROM ic_b;
ROLLBACK TO s;
SELECT is_of(self, 'ic_p') AS still_a_subclass FROM ic_a;
DELETE FROM ic_a;
COMMIT;
SELECT id, r FROM ic_holder ORDER BY id;
DROP TABLE ic_holder, ic_b, ic_a, ic_p;
RESET search_path;

-- A key registry whose primary key was made deferrable is refused cleanly
-- (review round 15).
SET search_path = public, objects;
CREATE TABLE dp_p (name text, k int);
SELECT create_class('dp_p');
SELECT create_key('dp_p', 'k');
ALTER TABLE dp_p_k_hkey DROP CONSTRAINT dp_p_k_hkey_pkey, ADD PRIMARY KEY (k) DEFERRABLE;
\set VERBOSITY terse
CREATE TABLE dp_s () INHERITS (dp_p);	-- fails
\set VERBOSITY default
ALTER TABLE dp_p_k_hkey DROP CONSTRAINT dp_p_k_hkey_pkey, ADD PRIMARY KEY (k);
CREATE TABLE dp_s () INHERITS (dp_p);
INSERT INTO dp_s (name, k) VALUES ('a', 1);
INSERT INTO dp_p (name, k) VALUES ('b', 1);	-- fails
DROP TABLE dp_s, dp_p;
RESET search_path;

