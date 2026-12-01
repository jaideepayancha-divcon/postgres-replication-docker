# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A demo/training setup (not production) of PostgreSQL 16 streaming replication in Docker Compose: one primary and one hot-standby replica, used to demonstrate manual failover and how Ignition (SCADA) connects via a multi-host JDBC URL. [README.md](README.md) is the full KT runbook (verification, failover, failback, troubleshooting) — read it for procedures rather than duplicating them here.

There is no build, lint, or test suite. The stack is driven by `docker compose`; queries are run in DBeaver (README gives the SQL).

## Common commands

```bash
docker compose up -d                 # start cluster
docker compose logs -f pg-replica    # watch base backup / standby start
docker compose down -v               # full reset (required to re-run init script or change passwords)
docker exec pg-primary psql -U postgres -tAc "SELECT pg_is_in_recovery();"   # f on primary, t on standby
docker exec pg-primary psql -U postgres -c "SELECT * FROM pg_stat_replication;"
docker exec pg-replica psql -U postgres -c "SELECT pg_promote();"            # manual failover
```

## Architecture

- [docker-compose.yml](docker-compose.yml) defines `pg-primary` (host port 5433) and `pg-replica` (host port 5434) on network `pgnet`, each with a named volume. Primary is started with `wal_level=replica`, `max_wal_senders`, `max_replication_slots`, `hot_standby=on` via `command:`.
- [primary-init/01-replication.sh](primary-init/01-replication.sh) is mounted into the primary's `/docker-entrypoint-initdb.d` (via `./primary-init`). It runs **only on an empty data volume**: creates `replicator` (REPLICATION) and `ignition_user` roles from env vars and appends a `host replication replicator all scram-sha-256` rule to `pg_hba.conf`.
- [replica-entrypoint.sh](replica-entrypoint.sh) replaces the image entrypoint on the replica. As root it fixes `$PGDATA` perms; if `PG_VERSION` is absent it waits for the primary (`pg_isready`), runs `pg_basebackup -R` (writes `standby.signal` + `primary_conninfo`), then `exec gosu postgres postgres`. Later starts reuse the existing data dir.
- Promotion and failback are **manual by design**; there are no monitor, guard or rebuild scripts. An operator runs `SELECT pg_promote();` on the replica. To restore replication afterwards, the old primary is rebuilt as a standby with `pg_basebackup -R` from the new primary (README section 6: a `docker compose run` one-liner for the demo, step-by-step shell commands for the two target Linux VMs).
- Ignition is not run in the stack; the README documents the connection properties only (`jdbc:postgresql://localhost:5433,localhost:5434/ignition`, `targetServerType=primary`).

## Gotchas

- The init script must live in `primary-init/` (mounted into `/docker-entrypoint-initdb.d`). Keep shell scripts LF-terminated; CRLF breaks them inside the containers.
- All usernames, passwords and the DB name come from `.env` (git-ignored; copy `.env.example`) via compose substitution. The scripts and README commands still assume the default `postgres` / `ignition` names in places. Changing any value requires `docker compose down -v`.
- After a failover, never restart the old primary as a primary (it has diverged and would be a second writable server); `docker start pg-primary` does exactly that. Rebuild it from the new primary first.
