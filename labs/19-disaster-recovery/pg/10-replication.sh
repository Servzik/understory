#!/bin/bash
# Runs once, from docker-entrypoint-initdb.d, on a new primary: allow streaming replication and base backups from the
# lab's Docker network. pg_hba's "all" database does not match replication connections, so they need their own line.
# Trust is acceptable only because the lab binds nothing to other hosts; a real setup uses a replication role with a
# password or certificates.
set -e
echo "host replication all all trust" >> "$PGDATA/pg_hba.conf"
psql -U postgres -c "CREATE TABLE t (id bigint PRIMARY KEY, tag text, payload text, ts timestamptz DEFAULT now())"
