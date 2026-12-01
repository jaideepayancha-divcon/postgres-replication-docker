#!/bin/bash
# Primary init script. The postgres image runs it once, on first start of the
# primary's empty data volume (it is mounted into /docker-entrypoint-initdb.d).
# It creates the replication role and the application role, and allows the
# replica to connect for replication.
# POSTGRES_USER, POSTGRES_DB, REPL_*, APP_* and PGDATA come from docker-compose.yml / .env.
set -e

# Create the two roles and give the application role access to the database.
#   REPL_USER - used by the replica's pg_basebackup (REPLICATION privilege only)
#   APP_USER  - the account Ignition connects with
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
  CREATE ROLE ${REPL_USER} WITH REPLICATION LOGIN PASSWORD '${REPL_PASSWORD}';
  CREATE ROLE ${APP_USER} WITH LOGIN PASSWORD '${APP_PASSWORD}';
  GRANT ALL PRIVILEGES ON DATABASE ${POSTGRES_DB} TO ${APP_USER};
EOSQL

# Allow replication connections from other containers on pgnet.
# The demo allows all addresses. Restrict this to the replica in production.
echo "host replication ${REPL_USER} all scram-sha-256" >> "$PGDATA/pg_hba.conf"
