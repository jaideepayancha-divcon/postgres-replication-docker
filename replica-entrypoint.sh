#!/bin/bash
# Replica entrypoint. Replaces the postgres image's own entrypoint.
# Runs as root, then drops to the postgres user with gosu.
#   1. On first start (empty data directory), copies the primary with pg_basebackup.
#   2. Starts the failover monitor in the background.
#   3. Starts PostgreSQL as a hot standby.
# On later starts it skips step 1 and reuses the existing data directory.
set -e

# Data directory inside the container (matches the replica-data volume).
PGDATA=/var/lib/postgresql/data
# pg_basebackup reads the replication password from this variable.
export PGPASSWORD="${REPL_PASSWORD}"

# Make sure the directory exists with the ownership and mode Postgres requires.
mkdir -p "$PGDATA"
chown postgres:postgres "$PGDATA"
chmod 0700 "$PGDATA"

# PG_VERSION is missing from an empty data directory, so this is the first start.
if [ ! -s "$PGDATA/PG_VERSION" ]; then
  # The primary may still be initializing; wait until it accepts connections.
  echo "Waiting for pg-primary..."
  until pg_isready -h pg-primary -p 5432 -U "${POSTGRES_USER}" >/dev/null 2>&1; do
    sleep 1
  done

  # Copy the primary's data files. -R writes standby.signal and primary_conninfo,
  # which is what makes this server start as a standby that streams from the primary.
  #   -Fp plain files, -Xs stream WAL during the backup, -P show progress
  echo "Taking base backup from pg-primary..."
  gosu postgres pg_basebackup \
    -h pg-primary -p 5432 -U "${REPL_USER}" \
    -D "$PGDATA" -Fp -Xs -P -R
fi

# Run the failover monitor beside the standby, the same way it runs on a
# standby VM. It waits for this server to accept connections before acting.
# The trailing & puts it in the background so Postgres can start below.
export PGDATA
PRIMARY_HOST=pg-primary gosu postgres /bin/bash /failover-monitor.sh &

# exec replaces this shell with Postgres, so Postgres receives Docker's stop signals.
echo "Starting standby..."
exec gosu postgres postgres -D "$PGDATA"
