#!/bin/bash
# Failover monitor. RUN THIS ON THE STANDBY HOST, as the postgres OS user.
#
# It watches the primary over the network. If the primary stays unreachable for
# FAIL_THRESHOLD consecutive checks, it promotes the LOCAL standby to read-write
# with `pg_ctl promote`. It promotes at most once, then exits. It never demotes,
# fences or rebuilds anything.
#
# Why on the standby: if this ran on the primary it would die with it, and
# promotion is a local operation (no password or network access to the standby).
#
# Settings (environment variables):
#   PRIMARY_HOST     required  hostname/IP of the primary
#   PRIMARY_PORT     5432
#   PGDATA           required  data directory of the LOCAL standby
#   PG_BIN           ""        directory with pg_ctl/pg_isready/psql if not on PATH
#                              (Debian/Ubuntu: /usr/lib/postgresql/16/bin)
#   CHECK_INTERVAL   2         seconds between checks
#   FAIL_THRESHOLD   3         consecutive failures before promoting
#   FENCE_CMD        ""        optional command run BEFORE promoting to stop the old
#                              primary (e.g. ssh stop, hypervisor power-off, firewall
#                              block). Empty = no fencing (the Docker demo).
#   FENCE_REQUIRED   false     true = do not promote unless FENCE_CMD succeeds (safest,
#                              but no failover if the primary cannot be fenced).
#                              false = promote anyway and rely on start-guard.sh.
set -u

PRIMARY_HOST="${PRIMARY_HOST:?PRIMARY_HOST is required}"
PRIMARY_PORT="${PRIMARY_PORT:-5432}"
PGDATA="${PGDATA:?PGDATA is required}"
CHECK_INTERVAL="${CHECK_INTERVAL:-2}"
FAIL_THRESHOLD="${FAIL_THRESHOLD:-3}"
FENCE_CMD="${FENCE_CMD:-}"
FENCE_REQUIRED="${FENCE_REQUIRED:-false}"
[ -n "${PG_BIN:-}" ] && PATH="$PG_BIN:$PATH"

log() { echo "[failover-monitor $(date +%H:%M:%S)] $*"; }

# Local standby check over the local socket (peer/trust auth, no password).
local_in_recovery() { psql -d postgres -tAc "SELECT pg_is_in_recovery();" 2>/dev/null; }

log "Waiting for local PostgreSQL to accept connections..."
until pg_isready -q; do sleep 1; done

# Do not act until the primary has been seen healthy at least once,
# otherwise a slow first start would trigger a false failover.
log "Waiting for primary $PRIMARY_HOST:$PRIMARY_PORT to come up..."
until pg_isready -q -h "$PRIMARY_HOST" -p "$PRIMARY_PORT"; do sleep 1; done
log "Primary is up. Checking every ${CHECK_INTERVAL}s, promote after ${FAIL_THRESHOLD} failures."

failures=0
while true; do
  if pg_isready -q -h "$PRIMARY_HOST" -p "$PRIMARY_PORT" -t 2; then
    failures=0
  else
    failures=$((failures + 1))
    log "Primary check failed (${failures}/${FAIL_THRESHOLD})"
  fi

  if [ "$failures" -ge "$FAIL_THRESHOLD" ]; then
    case "$(local_in_recovery)" in
      t)
        # Fence first: stop the old primary from accepting writes before this
        # server becomes writable, so the two are never writable at the same time.
        if [ -n "$FENCE_CMD" ]; then
          log "Fencing old primary: $FENCE_CMD"
          if bash -c "$FENCE_CMD"; then
            log "Fencing succeeded."
          elif [ "$FENCE_REQUIRED" = "true" ]; then
            log "Fencing FAILED and FENCE_REQUIRED=true. NOT promoting; will retry."
            sleep "$CHECK_INTERVAL"
            continue
          else
            log "Fencing failed (primary may be unreachable). Promoting anyway; start-guard.sh stops it returning as a primary."
          fi
        fi
        log "Primary is down. Promoting local standby..."
        if pg_ctl promote -D "$PGDATA" -w; then
          log "Promotion complete. This server is now read-write. Monitor exiting."
          exit 0
        fi
        log "pg_ctl promote failed; will retry."
        ;;
      f)
        log "Local server is already read-write. Nothing to do. Exiting."
        exit 0
        ;;
      *)
        log "Cannot query local PostgreSQL; will retry."
        ;;
    esac
  fi
  sleep "$CHECK_INTERVAL"
done
