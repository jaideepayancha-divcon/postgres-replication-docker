#!/bin/bash
# Primary entrypoint (Docker demo). Wraps the postgres image's own entrypoint.
# Runs start-guard.sh first: if the replica has been promoted, this (old) primary
# refuses to start, so it cannot come back as a second writable server.
# Otherwise it hands over to the image's normal entrypoint with the same arguments.
set -e

# The guard connects to the replica with the replication role.
export PGPASSWORD="${REPL_PASSWORD}"
PEER_HOST=pg-replica PEER_USER="${REPL_USER}" /bin/bash /start-guard.sh

# exec so Postgres receives Docker's stop signals; "$@" is the `command:` from compose.
exec docker-entrypoint.sh "$@"
