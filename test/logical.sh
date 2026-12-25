#!/bin/bash
# Logical replication of class tables, references and hierarchy keys, between
# two throw-away servers of the pg_config on the PATH.
set -euo pipefail
cd "$(dirname "$0")"
PG_CONFIG=${PG_CONFIG:-pg_config}
BIN=$("$PG_CONFIG" --bindir)
WORK=$(mktemp -d)
PUB=${PUB_PORT:-54391}
SUB=${SUB_PORT:-54392}

cleanup() {
	for n in pub sub; do
		[ -f "$WORK/$n/postmaster.pid" ] && "$BIN/pg_ctl" -D "$WORK/$n" -m immediate -w stop >/dev/null 2>&1
	done
	rm -rf "$WORK"
}
trap cleanup EXIT
fail() { echo "FAILED: $*" >&2; grep -E 'ERROR|FATAL|PANIC' "$WORK/sub.log" | sort | uniq -c | tail -5 >&2; exit 1; }
p() { "$BIN/psql" -XAtq -v ON_ERROR_STOP=1 -h "$WORK" -U postgres -d postgres -p "$1" "${@:2}"; }

for n in pub:$PUB sub:$SUB; do
	d=${n%:*}
	"$BIN/initdb" -D "$WORK/$d" -U postgres -A trust --no-sync >/dev/null
	printf '%s\n' "port = ${n#*:}" "unix_socket_directories = '$WORK'" "listen_addresses = ''" \
		"wal_level = logical" "fsync = off" >> "$WORK/$d/postgresql.conf"
	"$BIN/pg_ctl" -D "$WORK/$d" -l "$WORK/$d.log" -w start >/dev/null
done

SCHEMA="CREATE EXTENSION pg_objects; SET search_path = public, objects;
	CREATE TABLE person (name text, email text); SELECT create_class('person');
	CREATE TABLE employee (salary int, boss objects.ref) INHERITS (person);
	ALTER TABLE person ADD PRIMARY KEY (self); ALTER TABLE employee ADD PRIMARY KEY (self);
	SELECT reference('employee', 'boss', 'person'); SELECT create_key('person', 'email');"
# the tables get different OIDs: references travel by table name
p $SUB -c "CREATE TABLE filler (x int)" >/dev/null
for port in $PUB $SUB; do p $port -c "$SCHEMA" >/dev/null 2>&1; done
p $PUB -c "INSERT INTO person (name, email) VALUES ('Ann', 'ann@x')" \
	-c "CREATE PUBLICATION pub FOR TABLE ONLY person, ONLY employee"
p $SUB -c "CREATE SUBSCRIPTION sub CONNECTION 'host=$WORK port=$PUB user=postgres dbname=postgres' PUBLICATION pub" 2>/dev/null

await() {	# query, expected
	for _ in $(seq 100); do
		[ "$(p $SUB -c "$1")" = "$2" ] && return
		sleep 0.2
	done
	fail "'$1' gives '$(p $SUB -c "$1")', not '$2'"
}
await "SELECT string_agg(self || ' ' || name, ',') FROM person" "person:1 Ann"
p $PUB -c "INSERT INTO employee (name, email, boss) SELECT 'Bob', 'bob@x', self FROM person" \
	-c "UPDATE person SET name = upper(name)"
await "SELECT string_agg(self || ' ' || name, ',' ORDER BY name) FROM person" "person:1 ANN,employee:2 BOB"
await "SELECT (boss::person).name FROM employee" "ANN"
p $PUB -c "DELETE FROM employee"
await "SELECT count(*) FROM employee" 0
grep -q ERROR "$WORK/sub.log" && fail "errors on the subscriber"
# elsewhere the identity check is as strict as ever
[ "$(p $SUB -c "INSERT INTO person (self, name) VALUES (objects.make_ref('employee', 9), 'x')" 2>&1 | grep -c person_self_identity)" = 1 ] ||
	fail "the subscriber accepts a forged identity"
# the triggers do not fire for the apply worker; this makes up for it
p $SUB -c "SELECT objects.register_holder('person_email_hkey', 'person')" >/dev/null
[ "$(p $SUB -c "SELECT string_agg(email || holder, ',') FROM person_email_hkey")" = ann@xperson ] ||
	fail "the key registry of the subscriber cannot be brought up to date"
echo "logical replication: ok"
