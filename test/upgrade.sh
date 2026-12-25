#!/bin/bash
# Upgrade a database from version 1.0 and compare it with a new one.
#
# Needs a running server that has this version of pg_objects installed, and
# the right to write to its extension directory: the script of version 1.0 is
# put there for the duration of the test.
set -euo pipefail
cd "$(dirname "$0")"

PG_CONFIG=${PG_CONFIG:-pg_config}
BIN=$("$PG_CONFIG" --bindir)
EXTDIR=$("$PG_CONFIG" --sharedir)/extension
OLD=objects_upgrade_old
NEW=objects_upgrade_new
WORK=$(mktemp -d)
placed=

cleanup() {
	[ -n "$placed" ] && rm -f "$EXTDIR/pg_objects--1.0.sql"
	"$BIN/psql" -Xqd postgres -c "DROP DATABASE IF EXISTS $OLD" -c "DROP DATABASE IF EXISTS $NEW" \
		-c "DROP ROLE IF EXISTS regress_up_mallory" 2>/dev/null || true
	rm -rf "$WORK"
}
trap cleanup EXIT
run() { "$BIN/psql" -XAtq -v ON_ERROR_STOP=1 -d "$@"; }
fail() { echo "FAILED: $*" >&2; exit 1; }

if [ ! -e "$EXTDIR/pg_objects--1.0.sql" ]; then
	cp upgrade/pg_objects--1.0.sql "$EXTDIR/"
	placed=1
fi
run postgres -c "DROP DATABASE IF EXISTS $OLD" -c "DROP DATABASE IF EXISTS $NEW" 2>/dev/null
run postgres -c "CREATE DATABASE $OLD" -c "CREATE DATABASE $NEW"

cat > "$WORK/objects.sql" <<'SQL'
SET client_min_messages = warning;
SET search_path = public, objects;
CREATE TABLE person (name text, email text);
SELECT create_class('person');
CREATE TABLE employee (salary int, boss objects.ref) INHERITS (person);
SELECT reference('employee', 'boss', 'person', on_delete => 'set null');
SELECT create_key('person', 'email'), create_key('person', 'name', 'email');
CREATE SCHEMA "Odd ""Schema";
CREATE TABLE "Odd ""Schema"."Tab'le" ("co l" int, "$f$" text);
SELECT create_key('"Odd ""Schema"."Tab''le"', 'co l', '$f$');
INSERT INTO person (name, email) VALUES ('Ann', 'ann@x');
INSERT INTO employee (name, email, boss) SELECT 'Bob', 'bob@x', self FROM person;
SQL
run $OLD -c "CREATE EXTENSION pg_objects VERSION '1.0'" -f "$WORK/objects.sql" >/dev/null
run $NEW -c "CREATE EXTENSION pg_objects" -f "$WORK/objects.sql" >/dev/null

# a class whose cast function version 1.0 took from somebody else, in its
# original state, and one that has been changed since
run $OLD >/dev/null <<'SQL'
SET client_min_messages = warning;
CREATE ROLE regress_up_mallory;
GRANT CREATE, USAGE ON SCHEMA public TO regress_up_mallory;
CREATE TABLE loot (x int);
CREATE TABLE trap (x int);
SET ROLE regress_up_mallory;
CREATE FUNCTION loot(objects.ref) RETURNS loot LANGUAGE sql STABLE PARALLEL SAFE AS 'SELECT objects.deref($1, NULL::public.loot)';
CREATE FUNCTION trap(objects.ref) RETURNS trap LANGUAGE sql STABLE PARALLEL SAFE AS 'SELECT objects.deref($1, NULL::public.trap)';
RESET ROLE;
SELECT objects.create_class('loot'), objects.create_class('trap');
SET ROLE regress_up_mallory;
CREATE OR REPLACE FUNCTION trap(objects.ref) RETURNS trap LANGUAGE sql STABLE PARALLEL SAFE AS 'SELECT ROW(1, NULL)::public.trap';
SQL

# a registry that lacks one key and has another that no row has, and one that
# cannot be put right because the table has duplicates
run $OLD >/dev/null <<'SQL'
SET client_min_messages = warning;
SET search_path = public, objects;
CREATE TABLE lost (k text);
CREATE TABLE twice (k text);
SELECT create_key('lost', 'k'), create_key('twice', 'k');
INSERT INTO lost VALUES ('a'), ('b');
DELETE FROM lost_k_hkey WHERE k = 'a';
INSERT INTO lost_k_hkey VALUES ('ghost', 'lost');
SET session_replication_role = replica;
INSERT INTO twice VALUES ('a'), ('a');
-- a reference to nothing, which 1.0 could let in
CREATE TABLE owner (r objects.ref);
SELECT reference('owner', 'r', 'person');
INSERT INTO owner VALUES ('person:99');
SQL

run $OLD -c "ALTER EXTENSION pg_objects UPDATE" 2> "$WORK/warnings" || fail "$(cat "$WORK/warnings")"
grep -q 'function public.trap(objects.ref), which casts references to "public.trap", belongs to regress_up_mallory' "$WORK/warnings" ||
	fail "no warning about the changed cast function: $(cat "$WORK/warnings")"
grep -q 'the keys of "public.twice" in "public.twice_k_hkey" could not be checked' "$WORK/warnings" ||
	fail "no warning about the duplicate keys: $(cat "$WORK/warnings")"
[ "$(run $OLD -c "SELECT string_agg(k, ',' ORDER BY k) FROM lost_k_hkey")" = a,b ] ||
	fail "the damaged registry has not been put right"
grep -q 'checked reference "r" of "public.owner" refers to objects that do not exist, such as public.person:99' "$WORK/warnings" ||
	fail "no warning about the dangling reference: $(cat "$WORK/warnings")"
[ "$(grep -c WARNING "$WORK/warnings")" = 3 ] || fail "unexpected warnings: $(cat "$WORK/warnings")"
[ "$(run $OLD -c "SELECT proowner = (SELECT relowner FROM pg_class WHERE relname = 'loot') FROM pg_proc WHERE proname = 'loot'")" = t ] ||
	fail "the untouched cast function has not been handed over"

# both databases have the same extension ...
MEMBERS="SELECT pg_describe_object(d.classid, d.objid, d.objsubid) AS what,
	CASE d.classid WHEN 'pg_proc'::regclass THEN
		(SELECT ROW(p.prosrc, p.probin, p.prosqlbody IS NULL, pg_get_functiondef(p.oid), p.proacl, p.proowner = 10,
					obj_description(p.oid, 'pg_proc'))::text FROM pg_proc p WHERE p.oid = d.objid AND p.prokind = 'f')
	WHEN 'pg_class'::regclass THEN
		(SELECT ROW(pg_get_viewdef(c.oid), c.relacl, obj_description(c.oid, 'pg_class'))::text FROM pg_class c WHERE c.oid = d.objid)
	END AS definition
	FROM pg_depend d JOIN pg_extension e ON e.oid = d.refobjid AND d.refclassid = 'pg_extension'::regclass
	WHERE e.extname = 'pg_objects' AND d.deptype = 'e' ORDER BY 1"
run $OLD -c "$MEMBERS" > "$WORK/members.old"
run $NEW -c "$MEMBERS" > "$WORK/members.new"
[ "$(wc -l < "$WORK/members.new")" -gt 100 ] || fail "the comparison compares nothing"
diff "$WORK/members.old" "$WORK/members.new" || fail "an upgraded extension differs from a new one"

# ... and the same objects made with it
run $OLD -c "SET client_min_messages = warning" -c "DROP TABLE lost, twice, owner CASCADE" >/dev/null
run $OLD -c "DROP TABLE loot" -c "DROP FUNCTION trap(objects.ref) CASCADE" -c "DROP TABLE trap" \
	-c "REVOKE ALL ON SCHEMA public FROM regress_up_mallory" 2>/dev/null
for db in $OLD $NEW; do
	"$BIN/pg_dump" --no-sync $db | grep -v '^\\\(un\)\?restrict ' |
		sed -E '/^(GRANT|REVOKE) .* ON SCHEMA public/d' > "$WORK/dump.$db"
done
diff "$WORK/dump.$OLD" "$WORK/dump.$NEW" || fail "objects made with version 1.0 differ from new ones"

# ... which do their work
[ "$(run $OLD -c "INSERT INTO employee (name, email) VALUES ('Ann', 'ann@x')" 2>&1 | grep -c 'duplicate key')" = 1 ] ||
	fail "a hierarchy key is not enforced after the upgrade"
run $OLD -c "DELETE FROM person WHERE name = 'Ann'"
[ "$(run $OLD -c "SELECT count(*) FROM employee WHERE boss IS NULL")" = 1 ] || fail "SET NULL did not happen"
echo "upgrade from 1.0: ok"
