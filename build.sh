#!/bin/bash
# usage: ./build.sh              - clean build and install, using PG_CONFIG or pg_config on the PATH
#        ./build.sh debug|rel    - the same into one of the development workspace's
#                                  private PostgreSQL installs (needs ../tools/env.sh)
set -e
cd "$(dirname "$0")"
if [ -n "${1:-}" ]; then
	if [ ! -f ../tools/env.sh ]; then
		echo "build.sh $1 needs the development workspace; run ./build.sh without arguments" >&2
		exit 1
	fi
	. ../tools/env.sh; pgsel "$1"
	PG_CONFIG=$PGHOME/bin/pg_config
fi
PG_CONFIG=${PG_CONFIG:-pg_config}
make -s clean >/dev/null
make -s PG_CONFIG="$PG_CONFIG" 2>&1 | grep -E "warning|error" -A3 || true
make -s PG_CONFIG="$PG_CONFIG" install >/dev/null
make -s clean >/dev/null
echo "pg_objects installed into $("$PG_CONFIG" --bindir)"
