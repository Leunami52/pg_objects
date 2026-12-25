CREATE EXTENSION pg_objects;
SET search_path = public, objects;

-- the ref type
SELECT 'pg_class:1'::ref, 'pg_catalog.pg_class:-5'::ref;
SELECT 'nosuchtable:1'::ref;
SELECT 'pg_class'::ref;
SELECT 'pg_class:'::ref;
SELECT 'pg_class:x'::ref;
SELECT pg_input_is_valid('pg_class:7', 'objects.ref'), pg_input_is_valid('nosuch:7', 'objects.ref'),
       pg_input_is_valid('pg_class:9223372036854775808', 'objects.ref');
SELECT ref_class('pg_class:42'), ref_id('pg_class:42'), make_ref('pg_type', 9223372036854775807);
SELECT make_ref('pg_class', 1) = 'pg_class:1', make_ref('pg_class', 1) <> 'pg_class:2',
       'pg_class:1'::ref < 'pg_class:2', 'pg_class:2'::ref <= 'pg_class:2',
       'pg_class:3'::ref > 'pg_class:2', 'pg_class:2'::ref >= 'pg_class:3';
SELECT ref_hash('pg_class:1') = ref_hash('pg_class:1'), ref_hash('pg_class:1') <> ref_hash('pg_class:2');

-- classes
CREATE TABLE person (name text);
CREATE TABLE employee (salary numeric) INHERITS (person);
INSERT INTO person VALUES ('ann');
INSERT INTO employee VALUES ('bob', 10);
SELECT self_column('person');
SELECT create_class('person');
SELECT create_class('person');
SELECT create_class('employee');
SELECT self_column('person'), self_index('person'), self_index('employee');
SELECT tableoid::regclass, * FROM person ORDER BY self;

-- new subclasses are adopted automatically
CREATE TABLE manager (reports int) INHERITS (employee);
INSERT INTO manager (name, salary, reports) VALUES ('cy', 99, 3);
INSERT INTO person (name) VALUES ('dee');
-- (queries rather than \d, whose layout differs between versions of psql)
SELECT a.attname, a.atttypid::regtype, a.attnotnull, pg_get_expr(d.adbin, d.adrelid) AS default
FROM pg_attribute a LEFT JOIN pg_attrdef d ON (d.adrelid, d.adnum) = (a.attrelid, a.attnum)
WHERE a.attrelid = 'manager'::regclass AND a.attnum > 0 ORDER BY a.attnum;
SELECT conname, pg_get_constraintdef(oid) FROM pg_constraint
WHERE conrelid = 'manager'::regclass AND contype <> 'n' ORDER BY conname;
SELECT inhparent::regclass FROM pg_inherits WHERE inhrelid = 'manager'::regclass;
SELECT tableoid::regclass, name, self FROM person ORDER BY self;
SELECT * FROM classes ORDER BY class::text;
SELECT * FROM subclasses('person');
SELECT * FROM superclasses('manager');

-- identities cannot be forged or duplicated, in any table of the hierarchy
INSERT INTO employee (name, self) VALUES ('forged', 'person:1');
INSERT INTO employee (name, self) SELECT 'dup', self FROM ONLY employee;
INSERT INTO manager (name, self) VALUES ('null', NULL);
UPDATE person SET self = 'employee:1' WHERE name = 'ann';
SELECT count(*), count(DISTINCT self) FROM person;

-- an identity column declared up front keeps its position
CREATE TABLE vehicle (oid_ ref, plate text);
INSERT INTO vehicle (plate) VALUES ('AB-1');
SELECT create_class('vehicle', 'oid_');
INSERT INTO vehicle (plate) VALUES ('CD-2');
SELECT * FROM vehicle ORDER BY oid_;
CREATE TABLE notaref (self int);
SELECT create_class('notaref');

-- a table joining a hierarchy later is adopted too
CREATE TABLE truck (oid_ ref NOT NULL DEFAULT make_ref('truck', 1000), plate text, load int,
                    CONSTRAINT vehicle_oid__identity CHECK (ref_is_self(oid_, tableoid)));
ALTER TABLE truck INHERIT vehicle;
INSERT INTO truck (plate, load) VALUES ('EF-3', 7), ('GH-4', 8);
SELECT tableoid::regclass, * FROM vehicle ORDER BY oid_;

-- sorting, grouping, joining and indexing references
CREATE TABLE refs AS SELECT self AS r, name FROM person;
INSERT INTO refs SELECT r, name || '2' FROM refs;
CREATE INDEX ON refs USING hash (r);
ANALYZE refs;
SELECT r, count(*) FROM refs GROUP BY r ORDER BY r DESC;
SET enable_hashjoin = off; SET enable_nestloop = off;
SELECT p.name, x.name FROM person p JOIN refs x ON x.r = p.self ORDER BY 1, 2;
RESET enable_hashjoin; SET enable_mergejoin = off;
SELECT p.name, x.name FROM person p JOIN refs x ON x.r = p.self ORDER BY 1, 2;
RESET enable_nestloop; RESET enable_mergejoin;
SELECT min(r), max(r), min(r) FILTER (WHERE is_of(r, 'employee')) FROM refs;
SELECT is_of(r, 'employee'), ref_class(r), count(*) FROM refs GROUP BY 1, 2 ORDER BY ref_class(r)::text;

-- dropping a class needs no CASCADE; its references simply dangle
DROP TABLE manager;
SELECT count(*) FROM refs WHERE ref_exists(r);
