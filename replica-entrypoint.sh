#!/bin/bash
# Replica entrypoint. Runs as root, then drops to the postgres user.
# On first start (empty data directory), it takes a base backup from the primary.
# On later starts, it reuses the existing data directory.
set -e

PGDATA=/var/lib/postgresql/data
export PGPASSWORD="${REPL_PASSWORD}"

mkdir -p "$PGDATA"
chown postgres:postgres "$PGDATA"
chmod 0700 "$PGDATA"

if [ ! -s "$PGDATA/PG_VERSION" ]; then
  echo "Waiting for pg-primary..."
  until pg_isready -h pg-primary -p 5432 -U "${POSTGRES_USER}" >/dev/null 2>&1; do
    sleep 1
  done

  echo "Taking base backup from pg-primary..."
  gosu postgres pg_basebackup \
    -h pg-primary -p 5432 -U "${REPL_USER}" \
    -D "$PGDATA" -Fp -Xs -P -R
fi

# Run the failover monitor beside the standby, the same way it runs on a
# standby VM. It waits for this server to accept connections before acting.
export PGDATA
PRIMARY_HOST=pg-primary gosu postgres /bin/bash /failover-monitor.sh &

echo "Starting standby..."
exec gosu postgres postgres -D "$PGDATA"
