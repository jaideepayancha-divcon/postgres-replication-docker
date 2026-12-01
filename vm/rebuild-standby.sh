#!/bin/bash
# Failback helper. RUN THIS ON THE OLD PRIMARY VM, as root, after a failover.
#
# After failover the old primary's data has diverged from the new primary, so it
# must never be started as a primary again. This script rebuilds it as a standby
# of the NEW primary:
#   1. confirms the new primary is really read-write
#   2. stops local PostgreSQL
#   3. moves the old data directory aside (kept as a backup, never deleted)
#   4. copies the new primary with pg_basebackup -R (writes standby.signal and
#      primary_conninfo, so the server starts as a standby)
#   5. starts PostgreSQL and checks it is streaming
#
# Afterwards the roles are swapped: this VM is the standby, so it is the one that
# should run failover-monitor (see the README, "Failback on the VMs").
#
# Settings (environment variables):
#   NEW_PRIMARY_HOST  required  hostname/IP of the promoted server
#   REPL_USER         replicator
#   REPL_PASSWORD     optional  password of the replication role; if unset you are
#                               prompted (preferred: keeps it out of shell history)
#   PGDATA            required  data directory of THIS server
#   PG_BIN            ""        directory with pg_basebackup/psql if not on PATH
#   PG_SERVICE        postgresql   systemd unit name (RHEL: postgresql-16)
#   NEW_PRIMARY_PORT  5432
set -euo pipefail

NEW_PRIMARY_HOST="${NEW_PRIMARY_HOST:?NEW_PRIMARY_HOST is required}"
NEW_PRIMARY_PORT="${NEW_PRIMARY_PORT:-5432}"
REPL_USER="${REPL_USER:-replicator}"
PGDATA="${PGDATA:?PGDATA is required}"
PG_SERVICE="${PG_SERVICE:-postgresql}"
[ -n "${PG_BIN:-}" ] && PATH="$PG_BIN:$PATH"

log() { echo "[rebuild-standby $(date +%H:%M:%S)] $*"; }

[ "$(id -u)" -eq 0 ] || { echo "Run as root." >&2; exit 1; }

# Get the replication password without putting it in argv or shell history:
# use REPL_PASSWORD from the environment if exported, otherwise prompt for it.
if [ -z "${REPL_PASSWORD:-}" ]; then
  read -r -s -p "Replication password for $REPL_USER: " REPL_PASSWORD
  echo
fi
[ -n "$REPL_PASSWORD" ] || { echo "A replication password is required." >&2; exit 1; }

# Give the password to libpq through a temporary 0600 passfile owned by postgres,
# so it never appears in a process's command line. Removed on exit.
PASSFILE=$(mktemp)
trap 'rm -f "$PASSFILE"' EXIT
chown postgres:postgres "$PASSFILE"
chmod 0600 "$PASSFILE"
# .pgpass format is host:port:database:user:password (escape \ and : in the password).
escaped=${REPL_PASSWORD//\\/\\\\}; escaped=${escaped//:/\\:}
printf '%s:%s:*:%s:%s\n' "$NEW_PRIMARY_HOST" "$NEW_PRIMARY_PORT" "$REPL_USER" "$escaped" > "$PASSFILE"
unset REPL_PASSWORD escaped

as_postgres() { runuser -u postgres -- env PGPASSFILE="$PASSFILE" PATH="$PATH" "$@"; }

# 1. Refuse to continue unless the other server is a healthy, writable primary.
state=$(as_postgres psql -h "$NEW_PRIMARY_HOST" -p "$NEW_PRIMARY_PORT" -U "$REPL_USER" \
        -d postgres -tAc "SELECT pg_is_in_recovery();" 2>/dev/null || true)
if [ "$state" != "f" ]; then
  echo "$NEW_PRIMARY_HOST is not a reachable read-write primary (got: '${state}'). Aborting." >&2
  echo "Note: the replication role must be allowed to connect to database 'postgres' for this check," >&2
  echo "or promote/verify the new primary first." >&2
  exit 1
fi

# 2. Stop the old primary. It must not be running while its files are replaced.
log "Stopping $PG_SERVICE..."
systemctl stop "$PG_SERVICE"

# 3. Keep the diverged data for inspection; recover any rows written after failover from it if needed.
backup="${PGDATA}.old-primary.$(date +%Y%m%d-%H%M%S)"
log "Moving old data directory to $backup"
mv "$PGDATA" "$backup"
mkdir -p "$PGDATA"
chown postgres:postgres "$PGDATA"
chmod 0700 "$PGDATA"

# 4. Copy the new primary. -R configures this server as its standby.
log "Taking base backup from $NEW_PRIMARY_HOST..."
as_postgres pg_basebackup -h "$NEW_PRIMARY_HOST" -p "$NEW_PRIMARY_PORT" -U "$REPL_USER" \
  -D "$PGDATA" -Fp -Xs -P -R

# 5. Start as a standby and confirm it is receiving WAL.
log "Starting $PG_SERVICE as a standby..."
systemctl start "$PG_SERVICE"
sleep 3
log "pg_is_in_recovery() = $(runuser -u postgres -- env PATH="$PATH" psql -d postgres -tAc 'SELECT pg_is_in_recovery();')"
log "WAL receiver: $(runuser -u postgres -- env PATH="$PATH" psql -d postgres -tAc 'SELECT status FROM pg_stat_wal_receiver;')"
log "Done. Now install/enable failover-monitor on THIS VM with PRIMARY_HOST=$NEW_PRIMARY_HOST,"
log "and stop/disable it on $NEW_PRIMARY_HOST (it is the primary now)."
