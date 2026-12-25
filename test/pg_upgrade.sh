#!/bin/bash
# pg_upgrade of a database with classes, references and keys between two
# major versions: test/pg_upgrade.sh OLD_BINDIR NEW_BINDIR
# Both installations need this version of the extension.
set -euo pipefail
[ $# = 2 ] || { echo "usage: $0 OLD_BINDIR NEW_BINDIR" >&2; exit 2; }
OLD=$1
NEW=$2
PORT=${UPGRADE_PORT:-54393}
WORK=$(mktemp -d)

cleanup() {
	[ -f "$WORK/old/postmaster.pid" ] && "$OLD/pg_ctl" -D "$WORK/old" -m immediate -w stop >/dev/null 2>&1
	[ -f "$WORK/new/postmaster.pid" ] && "$NEW/pg_ctl" -D "$WORK/new" -m immediate -w stop >/dev/null 2>&1
	rm -rf "$WORK"
}
trap cleanup EXIT
fail() { echo "FAILED: $*" >&2; exit 1; }
q() { "$NEW/psql" -XAtq -v ON_ERROR_STOP=1 -h "$WORK" -p "$PORT" -U postgres -d postgres "$@"; }
start() { "$1/pg_ctl" -D "$WORK/$2" -l "$WORK/$2.log" -o "-p $PORT -k $WORK -c listen_addresses=''" -w start >/dev/null; }

"$OLD/initdb" -D "$WORK/old" -k -U postgres -A trust --no-sync >/dev/null
"$NEW/initdb" -D "$WORK/new" -k -U postgres -A trust --no-sync >/dev/null

start "$OLD" old
q >/dev/null 2>&1 <<'SQL'
CREATE EXTENSION pg_objects;
SET search_path = public, objects;
CREATE TABLE gone (x int);
CREATE TABLE person (name text, email text);
SELECT create_class('person');
CREATE TABLE employee (salary int) INHERITS (person);
CREATE TABLE "Odd Name" (x int) INHERITS (employee);
CREATE TABLE orders (id int PRIMARY KEY, customer ref);
SELECT reference('orders', 'customer', 'person', 'cascade');
SELECT create_key('person', 'email');
CREATE TABLE mail (email text REFERENCES person_email_hkey);
INSERT INTO person (name, email) VALUES ('Ann', 'ann@x');
INSERT INTO employee (name, email) VALUES ('Bob', 'bob@x');
INSERT INTO "Odd Name" (name, email) VALUES ('Cid', 'cid@x');
INSERT INTO orders SELECT row_number() OVER (ORDER BY name), self FROM person;
INSERT INTO mail VALUES ('bob@x');
CREATE VIEW buyers AS SELECT id, (customer::person).name FROM orders;
DROP TABLE gone;
SQL
STATE="SET search_path = public, objects;
	SELECT * FROM classes ORDER BY 1; SELECT * FROM reference_columns ORDER BY 1, 2;
	SELECT self, name FROM person ORDER BY 1; SELECT * FROM orders ORDER BY 1;
	SELECT * FROM buyers ORDER BY 1; SELECT * FROM person_email_hkey ORDER BY 1;
	SELECT customer ->> 'name', ref_exists(customer) FROM orders ORDER BY id;"
q -c "$STATE" > "$WORK/before"
[ "$(wc -l < "$WORK/before")" -gt 10 ] || fail "the old database is incomplete"
"$OLD/pg_ctl" -D "$WORK/old" -m fast -w stop >/dev/null

(cd "$WORK" && "$NEW/pg_upgrade" -b "$OLD" -B "$NEW" -d old -D new -U postgres -s "$WORK" --no-sync > upgrade.log 2>&1) ||
	{ tail -20 "$WORK/upgrade.log" >&2; fail "pg_upgrade"; }

start "$NEW" new
q -c "$STATE" > "$WORK/after"
diff "$WORK/before" "$WORK/after" || fail "the upgraded database differs"

refused() {	# statement, expected error
	local out
	out=$(q -c "SET search_path = public, objects" -c "$1" 2>&1) && fail "not refused: $1"
	[[ $out == *"$2"* ]] || fail "refused for another reason: $1: $out"
}
refused "INSERT INTO employee (name, email) VALUES ('Eve', 'ann@x')" "person_email_hkey_pkey"
refused "INSERT INTO orders VALUES (9, make_ref('person', 99))" "customer"
refused "DELETE FROM employee WHERE email = 'bob@x'" "mail"
q -c "SET search_path = public, objects" -c "DELETE FROM person WHERE name = 'Ann'" \
	-c "CREATE TABLE intern () INHERITS (employee)" \
	-c "INSERT INTO intern (name, email) VALUES ('Dee', 'dee@x')" \
	-c "INSERT INTO orders SELECT 4, self FROM intern" -c "DROP TABLE \"Odd Name\" CASCADE"
[ "$(q -c "SELECT string_agg(id || name, ',' ORDER BY id) FROM buyers WHERE name IS NOT NULL")" = "2Bob,4Dee" ] ||
	fail "references do not work after the upgrade"
[ "$(q -c "SELECT count(*) FROM person_email_hkey")" = "$(q -c "SELECT count(*) FROM person")" ] ||
	fail "the key registry is out of step after the upgrade"
grep -E 'TRAP|PANIC|signal' "$WORK/new.log" && fail "server log"
echo "pg_upgrade: ok"
