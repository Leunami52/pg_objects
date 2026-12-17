#!/bin/bash
# Round-trip a database that uses every pg_objects feature through pg_dump
# and psql, then check that the copy holds the same data and still enforces
# everything.  Needs a running server reachable through the usual PG* variables.
#
#   usage: test/dump_restore.sh [plain|custom]
set -euo pipefail
FORMAT=${1:-plain}
SRC=objects_dump_src
DST=objects_dump_dst
TMP=$(mktemp -d "$(cd "$(dirname "$0")" && pwd)/.dump.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
q() { psql -X -q -v ON_ERROR_STOP=1 "$@"; }

q -d postgres -c "DROP DATABASE IF EXISTS $SRC" -c "DROP DATABASE IF EXISTS $DST" \
              -c "CREATE DATABASE $SRC" -c "CREATE DATABASE $DST"

q -d $SRC <<'SQL' >/dev/null
CREATE EXTENSION pg_objects;
CREATE SCHEMA app;
SET search_path = app, objects;

-- a hierarchy with mutually referencing classes, in a non-default schema
CREATE TABLE person (self ref, name text, email text, employer ref);
CREATE TABLE employee (salary numeric) INHERITS (person);
CREATE TABLE "Manager" (reports int) INHERITS (employee);
CREATE TABLE company (cname text, ceo ref);
SELECT create_class('person');
SELECT create_class('company');
SELECT reference('person', 'employer', 'company', on_delete => 'set null');
SELECT reference('company', 'ceo', 'employee', "deferrable" => true);
SELECT create_key('person', 'email');

INSERT INTO company (cname) VALUES ('acme'), ('bolt');
INSERT INTO person (name, email) VALUES ('ann', 'ann@x');
INSERT INTO employee (name, email, salary, employer) SELECT 'bob', 'bob@x', 10, self FROM company WHERE cname = 'acme';
INSERT INTO "Manager" (name, email, salary, reports, employer) SELECT 'cy', 'cy@x', 99, 3, self FROM company WHERE cname = 'acme';
UPDATE company SET ceo = (SELECT self FROM "Manager" WHERE name = 'cy') WHERE cname = 'acme';

CREATE TABLE orders (id int PRIMARY KEY, customer ref, contact text REFERENCES person_email_hkey);
SELECT reference('orders', 'customer', 'person', on_delete => 'cascade');
INSERT INTO orders SELECT row_number() OVER (ORDER BY name), self, email FROM person;
-- an unchecked reference left dangling by the drop of a subclass
CREATE TABLE intern (until date) INHERITS (person);
INSERT INTO intern (name, email) VALUES ('ida', 'ida@x');
CREATE TABLE memo (about ref, txt text);
SELECT reference('memo', 'about', 'person', checked => false);
INSERT INTO memo SELECT self, 'on ' || name FROM person;
DROP TABLE intern;
CREATE VIEW order_report AS
	SELECT o.id, (o.customer::person).name, ((o.customer::person).employer::company).cname FROM orders o;
SQL

STATE=$(cat <<'SQL'
SET search_path = app, objects;
SELECT tableoid::regclass, * FROM person ORDER BY name;
SELECT * FROM company ORDER BY cname;
SELECT * FROM orders ORDER BY id;
SELECT about, ref_exists(about), txt FROM memo ORDER BY txt;
SELECT * FROM person_email_hkey ORDER BY email;
SELECT * FROM order_report ORDER BY id;
SELECT class, identity_column, superclasses FROM classes ORDER BY class::text;
SELECT * FROM reference_columns ORDER BY "table"::text, "column";
SELECT evtname FROM pg_event_trigger ORDER BY 1;
SELECT last_value FROM person_self_seq;
SQL
)

if [ "$FORMAT" = custom ]; then
	pg_dump -Fc -f "$TMP/dump" $SRC
	pg_restore --exit-on-error -d $DST "$TMP/dump"
else
	pg_dump -f "$TMP/dump.sql" $SRC
	q -d $DST -f "$TMP/dump.sql" >/dev/null
fi

psql -X -At -d $SRC -c "$STATE" > "$TMP/src.txt"
psql -X -At -d $DST -c "$STATE" > "$TMP/dst.txt"
if ! diff -u "$TMP/src.txt" "$TMP/dst.txt"; then
	echo "FAIL: restored database differs"; exit 1
fi

# The copy must enforce everything the original did.
expect_error() {  # $1 = SQLSTATE, $2 = statement
	local got
	got=$(psql -X -At -d $DST -v VERBOSITY=sqlstate -c "SET search_path = app, objects" -c "$2" 2>&1 >/dev/null | sed -n 's/^ERROR: *//p' | head -1 || true)
	if [ "$got" != "$1" ]; then echo "FAIL: expected SQLSTATE $1 but got '${got:-success}' for: $2"; exit 1; fi
}
expect_error 23503 "INSERT INTO orders VALUES (90, make_ref('person', 999), NULL)"
expect_error 23514 "INSERT INTO orders VALUES (90, make_ref('company', 1), NULL)"
expect_error 23503 "INSERT INTO orders VALUES (90, NULL, 'nobody@x')"
expect_error 23505 "INSERT INTO employee (name, email) VALUES ('dup', 'ann@x')"
expect_error 23514 "INSERT INTO employee (self, name) VALUES (make_ref('person', 77), 'forged')"
expect_error 23503 "DELETE FROM employee WHERE name = 'cy'"

q -d $DST <<'SQL' >/dev/null
SET search_path = app, objects;
-- identities continue after the restored ones, and new subclasses are adopted
CREATE TABLE intern (school text) INHERITS (employee);
INSERT INTO intern (name, email, school) VALUES ('ivy', 'ivy@x', 'mit');
INSERT INTO orders SELECT 91, self, NULL FROM intern;
DO $$
BEGIN
	IF (SELECT count(DISTINCT self) FROM person) <> (SELECT count(*) FROM person) THEN
		RAISE EXCEPTION 'duplicate identity after restore';
	END IF;
	IF (SELECT name FROM order_report WHERE id = 91) IS DISTINCT FROM 'ivy' THEN
		RAISE EXCEPTION 'dereferencing a new subclass failed';
	END IF;
END $$;
-- actions still fire
DELETE FROM company WHERE cname = 'bolt';
UPDATE company SET ceo = NULL;
DELETE FROM company;
DO $$
BEGIN
	IF EXISTS (SELECT FROM person WHERE employer IS NOT NULL) THEN
		RAISE EXCEPTION 'ON DELETE SET NULL did not fire';
	END IF;
END $$;
DELETE FROM intern;
DO $$
BEGIN
	IF EXISTS (SELECT FROM orders WHERE id = 91) OR EXISTS (SELECT FROM person_email_hkey WHERE email = 'ivy@x') THEN
		RAISE EXCEPTION 'cascade or key registry maintenance did not fire';
	END IF;
END $$;
-- a class can still be dropped without CASCADE
DROP VIEW order_report;
DROP TABLE intern;
DELETE FROM orders;
DROP TABLE "Manager";
SQL

q -d postgres -c "DROP DATABASE $SRC" -c "DROP DATABASE $DST"
echo "dump/restore ($FORMAT): OK"
