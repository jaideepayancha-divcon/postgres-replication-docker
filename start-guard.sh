#!/bin/bash
# Start guard. Run it BEFORE PostgreSQL starts on a server that is configured as
# (or may once have been) a primary. It stops an old primary that returns after a
# failover from starting as a second writable primary (split brain).
#
# Rule: refuse to start if the peer server is reachable and read-write, UNLESS this
# server is already set up as a standby (standby.signal exists, i.e. it was rebuilt
# with vm/rebuild-standby.sh). If the peer is unreachable, or the check cannot run,
# the server is allowed to start (fail-open, so one dead server never blocks the other).
#
# Exit 0 = allowed to start. Exit 1 = refused; run vm/rebuild-standby.sh first.
#
# Settings (environment variables):
#   PEER_HOST    required  the OTHER server (the one that may have been promoted)
#   PEER_PORT    5432
#   PEER_USER    replicator  role used for the check; password via PGPASSWORD or ~/.pgpass
#   PGDATA       required  data directory of THIS server
#   PG_BIN       ""        directory with psql if not on PATH
#
# Docker demo: called by primary-entrypoint.sh.
# VMs: called by a systemd drop-in, see vm/postgresql-guard.conf.
set -u

PEER_HOST="${PEER_HOST:?PEER_HOST is required}"
PEER_PORT="${PEER_PORT:-5432}"
PEER_USER="${PEER_USER:-replicator}"
PGDATA="${PGDATA:?PGDATA is required}"
[ -n "${PG_BIN:-}" ] && PATH="$PG_BIN:$PATH"

# systemd on some distributions runs ExecStartPre as root; use the postgres
# user so ~postgres/.pgpass is found. Environment is preserved.
[ "$(id -u)" -eq 0 ] && exec runuser -u postgres -- "$0" "$@"

log() { echo "[start-guard] $*"; }

# A rebuilt standby is exactly what we want to start.
if [ -f "$PGDATA/standby.signal" ]; then
  log "This server is configured as a standby. Allowed to start."
  exit 0
fi

state=$(PGCONNECT_TIMEOUT=3 psql -w -h "$PEER_HOST" -p "$PEER_PORT" -U "$PEER_USER" \
        -d postgres -tAc "SELECT pg_is_in_recovery();" 2>/dev/null)

if [ "$state" = "f" ]; then
  log "REFUSING TO START: $PEER_HOST is up and read-write (it was promoted)."
  log "Starting this server as a primary would create two writable servers (split brain)."
  log "Rebuild this server as a standby of $PEER_HOST first (vm/rebuild-standby.sh, or in the demo: docker compose down -v)."
  exit 1
fi

log "Peer $PEER_HOST is not a read-write primary (state='${state:-unreachable}'). Allowed to start."
exit 0
