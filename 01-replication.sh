#!/bin/bash
# Runs once, on first start of the primary's empty data volume.
set -e

# Ignition application role and replication role.
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
  CREATE ROLE replicator WITH REPLICATION LOGIN PASSWORD '${REPL_PASSWORD}';
  CREATE ROLE ignition_user WITH LOGIN PASSWORD '${IGNITION_PASSWORD}';
  GRANT ALL PRIVILEGES ON DATABASE ${POSTGRES_DB} TO ignition_user;
EOSQL

# Allow replication connections from other containers on pgnet.
# The demo allows all addresses. Restrict this to the replica in production.
echo "host replication replicator all scram-sha-256" >> "$PGDATA/pg_hba.conf"
