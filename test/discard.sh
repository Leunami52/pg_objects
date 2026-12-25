#!/bin/sh
# Run the regression suites with cache discarding forced on
# (debug_discard_caches = 1): every cached catalog entry is thrown away at
# every opportunity, which shows any use of one that has gone stale.
#
# That makes everything slow, so the suites run side by side, each in a
# database of its own, with the row and repetition counts that only add
# time turned down (planner compares against expected/planner_1.out).
#
# usage: test/discard.sh [suite ...]
# (server running; pg_config on the PATH; PGHOST, PGPORT, PGUSER set as needed)
set -u
cd "$(dirname "$0")/.."
PG_REGRESS="$(dirname "$(pg_config --pgxs)")/../test/regress/pg_regress"
OUT="${DISCARD_OUT:-test/discard_out}"
SUITES="${*:-identity deref reference hkey cache planner review hardening review2}"
rm -rf "$OUT"; mkdir -p "$OUT"
for s in $SUITES; do
	mkdir -p "$OUT/$s"
	# the first suite creates the extension itself; the others expect it
	load="--load-extension=pg_objects"
	[ "$s" = identity ] && load=""
	PGOPTIONS="-c debug_discard_caches=1 -c regress.iterations=${DISCARD_ITERATIONS:-50} -c regress.rows=120" \
		"$PG_REGRESS" --inputdir=test --outputdir="$OUT/$s" --expecteddir=test \
		--bindir="$(pg_config --bindir)" $load --dbname="discard_$s" "$s" > "$OUT/$s.log" 2>&1 &
done
wait
status=0
for s in $SUITES; do
	grep -E "^(ok|not ok)" "$OUT/$s.log" || { echo "not ok - $s (no result; see $OUT/$s.log)"; status=1; }
	grep -q "^not ok" "$OUT/$s.log" && status=1
done
for s in $SUITES; do psql -qX -d postgres -c "DROP DATABASE IF EXISTS discard_$s" >/dev/null 2>&1; done
exit $status
