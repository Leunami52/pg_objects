#!/bin/bash
# usage: ./build.sh debug|rel   - build and install pg_objects into that PostgreSQL install
set -e
cd "$(dirname "$0")"; . ../tools/env.sh; pgsel "${1:-debug}"
make -s clean >/dev/null
make -s PG_CONFIG=$PGHOME/bin/pg_config 2>&1 | grep -E "warning|error" -A3 || true
make -s PG_CONFIG=$PGHOME/bin/pg_config install >/dev/null
make -s clean >/dev/null
echo "pg_objects installed into $PGHOME"
