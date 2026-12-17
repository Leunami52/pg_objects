SET search_path = public, objects;

CREATE TABLE party (name text);
CREATE TABLE org (vat text) INHERITS (party);
SELECT create_class('party');
INSERT INTO party (name) VALUES ('p1'), ('p2');
INSERT INTO org (name, vat) VALUES ('o1', 'AT1'), ('o2', 'AT2');

CREATE TABLE invoice (id int, payer ref, issuer ref);
INSERT INTO invoice SELECT 1, self, NULL FROM party WHERE name = 'p1';
INSERT INTO invoice VALUES (2, 'party:999', NULL);

-- validation of existing rows
SELECT reference('invoice', 'payer', 'party');
DELETE FROM invoice WHERE id = 2;
SELECT reference('invoice', 'nosuch', 'party');
SELECT reference('invoice', 'id', 'party');
SELECT reference('invoice', 'payer', 'invoice');
SELECT reference('invoice', 'payer', 'party', on_delete => 'explode');
SELECT reference('invoice', 'payer', 'party');
SELECT reference('invoice', 'issuer', 'org', on_delete => 'set null');
\d invoice
SELECT * FROM reference_columns WHERE "table" = 'invoice'::regclass ORDER BY "column";

-- scope
INSERT INTO invoice SELECT 3, p.self, p.self FROM party p WHERE name = 'p2';
INSERT INTO invoice VALUES (3, 'invoice:1', NULL);
-- existence, in any table of the target hierarchy
INSERT INTO invoice VALUES (3, 'party:999', NULL);
INSERT INTO invoice VALUES (3, 'org:999', NULL);
INSERT INTO invoice SELECT 3, p.self, o.self FROM party p, org o WHERE p.name = 'p2' AND o.name = 'o1';
INSERT INTO invoice SELECT 4, o.self, o.self FROM org o WHERE o.name = 'o2';
UPDATE invoice SET payer = 'org:999' WHERE id = 4;
UPDATE invoice SET id = id WHERE id = 4;

-- restrict
DELETE FROM party WHERE name = 'p1';
DELETE FROM org WHERE name = 'o2';
UPDATE party SET self = make_ref(tableoid, 777) WHERE name = 'p2';
UPDATE party SET name = 'p2x' WHERE name = 'p2';
-- set null
UPDATE invoice SET payer = (SELECT self FROM party WHERE name = 'p1') WHERE id = 4;
DELETE FROM org WHERE name = 'o2';
SELECT * FROM invoice ORDER BY id;
-- an unreferenced object can go
INSERT INTO party (name) VALUES ('free');
DELETE FROM party WHERE name = 'free';

-- cascade, through a subclass that is created after the reference
CREATE TABLE memo (about ref, txt text);
SELECT reference('memo', 'about', 'party', on_delete => 'cascade');
CREATE TABLE charity (cause text) INHERITS (org);
INSERT INTO charity (name, cause) VALUES ('c1', 'cats');
INSERT INTO memo SELECT self, 'on ' || name FROM party;
INSERT INTO invoice SELECT 5, self, self FROM charity;
SELECT tgname FROM pg_trigger WHERE tgrelid = 'charity'::regclass AND NOT tgisinternal ORDER BY 1;
DELETE FROM charity;
UPDATE invoice SET payer = NULL WHERE id = 5;
DELETE FROM charity;
SELECT * FROM memo ORDER BY txt;
SELECT * FROM invoice ORDER BY id;

-- a referencing table with children: checks are inherited as well
CREATE TABLE credit_note (reason text) INHERITS (invoice);
INSERT INTO credit_note VALUES (9, 'party:999', NULL, 'x');
INSERT INTO credit_note SELECT 9, self, NULL, 'x' FROM party WHERE name = 'p2x';
DELETE FROM party WHERE name = 'p2x';
SELECT * FROM reference_columns WHERE "table" = 'credit_note'::regclass ORDER BY "column";

-- circular references need a deferrable check
CREATE TABLE dept (dname text, head ref);
SELECT create_class('dept');
CREATE TABLE staff (sname text, dept ref);
SELECT create_class('staff');
SELECT reference('staff', 'dept', 'dept');
SELECT reference('dept', 'head', 'staff', "deferrable" => true);
BEGIN;
SET CONSTRAINTS ALL DEFERRED;
INSERT INTO dept (self, dname, head) VALUES (make_ref('dept', 100), 'R&D', make_ref('staff', 100));
INSERT INTO staff (self, sname, dept) VALUES (make_ref('staff', 100), 'hedy', make_ref('dept', 100));
COMMIT;
BEGIN;
SET CONSTRAINTS ALL DEFERRED;
INSERT INTO dept (dname, head) VALUES ('Ops', make_ref('staff', 200));
COMMIT;
SELECT d.dname, (d.head::staff).sname, ((d.head::staff).dept::dept).dname AS back FROM dept d;
-- deleting both ends in one transaction
BEGIN;
SET CONSTRAINTS ALL DEFERRED;
DELETE FROM staff;
DELETE FROM dept;
COMMIT;
SELECT count(*) FROM dept, staff;

-- ON DELETE actions are carried out at once even when constraints are
-- deferred; only the "nothing restricts this" check waits for commit
CREATE TABLE act_obj (label text);
SELECT create_class('act_obj');
CREATE TABLE act_casc (o ref);
CREATE TABLE act_null (o ref);
CREATE TABLE act_rest (o ref);
SELECT reference('act_casc', 'o', 'act_obj', 'cascade');
SELECT reference('act_null', 'o', 'act_obj', 'set null', "deferrable" => true);
SELECT reference('act_rest', 'o', 'act_obj', "deferrable" => true);
INSERT INTO act_obj (label) VALUES ('a'), ('b');
INSERT INTO act_casc SELECT self FROM act_obj;
INSERT INTO act_null SELECT self FROM act_obj;
INSERT INTO act_rest SELECT self FROM act_obj WHERE label = 'b';
BEGIN;
SET CONSTRAINTS ALL DEFERRED;
DELETE FROM act_obj WHERE label = 'a';
SELECT (SELECT count(*) FROM act_casc) AS cascaded_to, (SELECT count(o) FROM act_null) AS not_nulled;
COMMIT;
BEGIN;
SET CONSTRAINTS ALL DEFERRED;
DELETE FROM act_obj WHERE label = 'b';
SELECT count(*) AS still_restricting FROM act_rest;
COMMIT;
BEGIN;
SET CONSTRAINTS ALL DEFERRED;
DELETE FROM act_obj WHERE label = 'b';
DELETE FROM act_rest;
COMMIT;
SELECT (SELECT count(*) FROM act_obj) AS objects, (SELECT count(*) FROM act_casc) AS casc, (SELECT count(o) FROM act_null) AS nulls;
DROP TABLE act_casc, act_null, act_rest, act_obj;

-- unchecked but scoped
CREATE TABLE bookmark (target ref);
SELECT reference('bookmark', 'target', 'org', checked => false);
INSERT INTO bookmark VALUES ('org:12345');
INSERT INTO bookmark VALUES ('party:1');
SELECT * FROM reference_columns WHERE "table" = 'bookmark'::regclass;

-- removing a reference constraint
SELECT unreference('invoice', 'payer');
INSERT INTO invoice VALUES (20, 'invoice:1', NULL);
SELECT * FROM reference_columns WHERE "table" IN ('invoice'::regclass, 'credit_note'::regclass) ORDER BY "table"::text, "column";

-- rollback to savepoint leaves caches consistent
BEGIN;
SAVEPOINT s;
CREATE TABLE ngo () INHERITS (org);
INSERT INTO ngo (name) VALUES ('n1');
INSERT INTO memo SELECT self, 'ngo' FROM ngo;
ROLLBACK TO s;
INSERT INTO memo VALUES ('org:999', 'bad');
COMMIT;
SELECT is_of(make_ref('org', 1), 'party'), is_of(make_ref('party', 1), 'org');

-- TRUNCATE of a referenced class is guarded like DELETE
CREATE TABLE asset (tag text);
CREATE TABLE laptop () INHERITS (asset);
SELECT create_class('asset');
CREATE TABLE loan (item ref, who text);
CREATE TABLE audit (item ref);
CREATE TABLE note (item ref, txt text);
SELECT reference('loan', 'item', 'asset');
SELECT reference('audit', 'item', 'asset', on_delete => 'cascade');
SELECT reference('note', 'item', 'asset', on_delete => 'set null');
INSERT INTO asset (tag) VALUES ('a1');
INSERT INTO laptop (tag) VALUES ('l1'), ('l2');
INSERT INTO loan SELECT self, 'x' FROM asset;
INSERT INTO audit SELECT self FROM asset;
INSERT INTO note SELECT self, tag FROM asset;
TRUNCATE laptop;
TRUNCATE asset;
SELECT count(*) FROM asset;
DELETE FROM loan WHERE is_of(item, 'laptop');
TRUNCATE laptop;
SELECT * FROM audit;
SELECT * FROM note ORDER BY txt;
TRUNCATE asset, loan;
SELECT (SELECT count(*) FROM asset) AS assets, (SELECT count(*) FROM loan) AS loans, (SELECT count(*) FROM audit) AS audits;
SELECT tgname FROM pg_trigger WHERE tgrelid = 'laptop'::regclass AND NOT tgisinternal ORDER BY 1;

-- If the trigger that carries out CASCADE and SET NULL is disabled, the
-- delete is refused: nothing else would deal with the references.
CREATE TABLE off_obj (label text);
SELECT create_class('off_obj');
CREATE TABLE off_link (o ref);
SELECT reference('off_link', 'o', 'off_obj', 'cascade');
INSERT INTO off_obj (label) VALUES ('a');
INSERT INTO off_link SELECT self FROM off_obj;
ALTER TABLE off_obj DISABLE TRIGGER objects_ref_guard_act;
DELETE FROM off_obj;
SELECT (SELECT count(*) FROM off_obj) AS objects, (SELECT count(*) FROM off_link) AS links;
-- the same if it is set to fire in replication sessions only
ALTER TABLE off_obj ENABLE REPLICA TRIGGER objects_ref_guard_act;
DELETE FROM off_obj;
-- but not if it merely has another name
ALTER TABLE off_obj ENABLE TRIGGER objects_ref_guard_act;
ALTER TRIGGER objects_ref_guard_act ON off_obj RENAME TO renamed_act;
DELETE FROM off_obj;
SELECT (SELECT count(*) FROM off_obj) AS objects, (SELECT count(*) FROM off_link) AS links;
DROP TABLE off_link, off_obj;
