#!/bin/bash
# Classes, references and keys on a hot standby: everything can be read there,
# and whatever would write says so.  Starts two throw-away servers of the
# pg_config on the PATH.
set -euo pipefail
cd "$(dirname "$0")"
PG_CONFIG=${PG_CONFIG:-pg_config}
BIN=$("$PG_CONFIG" --bindir)
WORK=$(mktemp -d)
PRIMARY=${PRIMARY_PORT:-54393}
STANDBY=${STANDBY_PORT:-54394}

cleanup() {
	for n in standby primary; do
		[ -f "$WORK/$n/postmaster.pid" ] && "$BIN/pg_ctl" -D "$WORK/$n" -m immediate -w stop >/dev/null 2>&1
	done
	rm -rf "$WORK"
}
trap cleanup EXIT
trap 'echo "FAILED at line $LINENO" >&2' ERR
fail() { echo "FAILED: $*" >&2; exit 1; }
p() { "$BIN/psql" -XAtq -v ON_ERROR_STOP=1 -h "$WORK" -U postgres -d postgres -p "$1" "${@:2}"; }

"$BIN/initdb" -D "$WORK/primary" -U postgres -A trust --no-sync >/dev/null
printf '%s\n' "port = $PRIMARY" "unix_socket_directories = '$WORK'" "listen_addresses = ''" \
	"wal_level = replica" "fsync = off" >> "$WORK/primary/postgresql.conf"
"$BIN/pg_ctl" -D "$WORK/primary" -l "$WORK/primary.log" -w start >/dev/null
"$BIN/pg_basebackup" -h "$WORK" -p "$PRIMARY" -U postgres -D "$WORK/standby" -R -c fast --no-sync
echo "port = $STANDBY" >> "$WORK/standby/postgresql.conf"
"$BIN/pg_ctl" -D "$WORK/standby" -l "$WORK/standby.log" -w start >/dev/null

catch_up() {
	local lsn
	lsn=$(p "$PRIMARY" -c "SELECT pg_current_wal_lsn()")
	for _ in $(seq 100); do
		[ "$(p "$STANDBY" -c "SELECT pg_last_wal_replay_lsn() >= '$lsn'")" = t ] && return
		sleep 0.2
	done
	fail "the standby does not catch up"
}
expect() {	# what, query, expected
	local got
	got=$(p "$STANDBY" -c "$2" 2>&1) || true
	[ "$got" = "$3" ] || fail "$1: '$got', not '$3'"
}

p "$PRIMARY" >/dev/null 2>&1 <<'SQL'
CREATE EXTENSION pg_objects;
ALTER DATABASE postgres SET search_path = public, objects;
\connect
CREATE TABLE person (name text, town text DEFAULT 'old');
SELECT create_class('person');
CREATE TABLE employee (salary int, boss ref) INHERITS (person);
SELECT reference('employee', 'boss', 'person');
SELECT create_key('person', 'name');
INSERT INTO person (name) VALUES ('Ann');
INSERT INTO employee (name, salary, boss) SELECT 'Bob', 5, self FROM person;
INSERT INTO employee (name, salary, boss) SELECT 'Cid', 4, self FROM employee;
SQL
catch_up

for join in off on; do
	expect "dereference, join $join" "SET pg_objects.deref_join = $join;
		SELECT string_agg((boss::person).name, ',' ORDER BY self) FROM employee" "Ann,Bob"
	expect "path, join $join" "SET pg_objects.deref_join = $join;
		SELECT ((boss::employee).boss::person).name FROM employee WHERE name = 'Cid'" "Ann"
done
expect "operators" "SELECT boss->'boss'->>'name' FROM employee WHERE name = 'Cid'" "Ann"
expect "json" "SELECT to_json(boss)->>'name' FROM employee WHERE name = 'Cid'" "Bob"
expect "registry" "SELECT key_registry('person', 'name')" "person_name_hkey"

# A session of the standby whose plan is cached sees what the primary does.
mkfifo "$WORK/in"
"$BIN/psql" -XAtq -h "$WORK" -U postgres -d postgres -p "$STANDBY" < "$WORK/in" > "$WORK/out" 2>&1 &
session=$!
exec 3> "$WORK/in"
echo "SET plan_cache_mode = force_generic_plan;
	PREPARE q AS SELECT string_agg((boss::person).town, ',' ORDER BY self) FROM employee;
	EXECUTE q;" >&3
for _ in $(seq 100); do grep -q "old,old" "$WORK/out" && break; sleep 0.1; done
p "$PRIMARY" -c "ALTER TABLE person DROP COLUMN town" \
	-c "ALTER TABLE person ADD COLUMN town text DEFAULT 'new'"
catch_up
echo "EXECUTE q;" >&3
exec 3>&-
wait "$session" || true
[ "$(cat "$WORK/out")" = $'old,old\nnew,new' ] ||
	fail "a cached query after a change on the primary: $(cat "$WORK/out")"

# What writes is refused by name, not by a failure in the middle of a commit.
while IFS= read -r call; do
	got=$(p "$STANDBY" -c "SELECT $call" 2>&1) || true
	[[ $got == *"ERROR:  cannot "*"during recovery"* || $got == *"ERROR:  cannot "*"read-only transaction"* ||
		$got == *"ERROR:  cannot acquire lock mode"*"recovery is in progress"* ]] ||
		fail "$call on a standby: $got"
done <<'CALLS'
create_class('person')
reference('employee', 'boss', 'person')
unreference('employee', 'boss')
create_key('person', 'self')
register_holder('person_name_hkey', 'person')
purge_holder('person_name_hkey', 1)
replan_dereferences('person')
CALLS
expect "rebinding casts" "DO 'BEGIN PERFORM objects.rebind_casts(); EXCEPTION WHEN read_only_sql_transaction THEN NULL; END'" ""
grep -E 'PANIC|TRAP|AbortTransaction|new WAL entries' "$WORK/standby.log" && fail "see above"

# After a promotion everything is enforced as before.
"$BIN/pg_ctl" -D "$WORK/standby" -w promote >/dev/null
[[ $(p "$STANDBY" -c "DELETE FROM person WHERE self::text = 'person:1'" 2>&1) == *"violates checked reference"* ]] ||
	fail "a promoted standby does not protect referenced objects"
expect "identities after a promotion" \
	"INSERT INTO person DEFAULT VALUES; SELECT count(DISTINCT self) = count(*) FROM person" t
echo "hot standby: ok"
