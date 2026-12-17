-- A tour of pg_objects.  Run with:  psql -f demo.sql  in an empty database.
CREATE EXTENSION IF NOT EXISTS pg_objects;
SET search_path = public, objects;

-- 1. Classes: ordinary inheritance tables that gain an object identity ------
CREATE TABLE person   (name text, email text);
CREATE TABLE employee (salary numeric) INHERITS (person);
CREATE TABLE company  (cname text);
SELECT create_class('person');
SELECT create_class('company');

-- tables created later join their hierarchy by themselves
CREATE TABLE manager (reports int) INHERITS (employee);

INSERT INTO person   (name, email) VALUES ('Ann', 'ann@example.org');
INSERT INTO employee (name, email, salary) VALUES ('Bob', 'bob@example.org', 50);
INSERT INTO manager  (name, email, salary, reports) VALUES ('Cy', 'cy@example.org', 90, 4);
INSERT INTO company  (cname) VALUES ('Acme');

-- identities are unique across the whole hierarchy and say where the row lives
SELECT self, name FROM person ORDER BY name;

-- 2. References -------------------------------------------------------------
ALTER TABLE person  ADD COLUMN employer ref;
ALTER TABLE company ADD COLUMN ceo ref;
SELECT reference('person',  'employer', 'company', on_delete => 'set null');
SELECT reference('company', 'ceo',      'employee');      -- any employee, managers included

UPDATE person  SET employer = (SELECT self FROM company WHERE cname = 'Acme') WHERE name <> 'Ann';
UPDATE company SET ceo = (SELECT self FROM manager WHERE name = 'Cy');

-- 3. Navigation: follow references without writing joins ----------------------
SELECT name, (employer::company).cname AS works_for,
       ((employer::company).ceo::employee).name AS boss
FROM person ORDER BY name;

-- the row comes back as the class it really is
SELECT cname, to_json(ceo) FROM company;
-- late-bound access to attributes the static type does not have
SELECT cname, ceo ->> 'reports' AS ceo_reports FROM company;

-- 4. Integrity across the hierarchy -------------------------------------------
-- (each of the following statements fails)
\set ON_ERROR_STOP off
UPDATE company SET ceo = (SELECT self FROM person WHERE name = 'Ann');   -- Ann is not an employee
UPDATE company SET ceo = 'manager:999';                                  -- no such object
DELETE FROM manager WHERE name = 'Cy';                                   -- still referenced as ceo
INSERT INTO employee (self, name) VALUES ('person:1', 'Mallory');        -- identities cannot be forged
\set ON_ERROR_STOP on

-- 5. Keys that span the hierarchy ----------------------------------------------
SELECT create_key('person', 'email');
\set ON_ERROR_STOP off
INSERT INTO manager (name, email) VALUES ('Imposter', 'ann@example.org');  -- fails: Ann has it
\set ON_ERROR_STOP on
-- and other tables can reference such a key with an ordinary foreign key
CREATE TABLE login (email text REFERENCES person_email_hkey, at timestamptz DEFAULT now());
INSERT INTO login (email) VALUES ('cy@example.org');

-- 6. Introspection ---------------------------------------------------------------
SELECT * FROM classes ORDER BY class::text;
SELECT * FROM reference_columns ORDER BY 1, 2;
