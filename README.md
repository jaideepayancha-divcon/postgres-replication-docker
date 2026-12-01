# PostgreSQL Streaming Replication in Docker: KT Runbook

This runbook runs a primary and a replica as Docker containers on one host, then shows failover to the replica and how Ignition connects to both.

This setup is for demonstration and training. For production, follow the VM guide (`postgres_replication_kt.md`) and restrict `pg_hba.conf` to the replica's address.

## Project layout

```
pg-replication-docker/
├── docker-compose.yml
├── primary-init/
│   └── 01-replication.sh      # creates replicator and ignition_user roles, allows replication
└── replica-entrypoint.sh      # takes a base backup on first start, then runs as standby
```

| Container  | Role    | Host port | Container port |
|------------|---------|-----------|----------------|
| pg-primary | Primary | 5433      | 5432           |
| pg-replica | Standby | 5434      | 5432           |

Credentials in the demo (change them for anything real):

| User          | Password                 | Purpose              |
|---------------|--------------------------|----------------------|
| postgres      | change_me_postgres       | Admin                |
| replicator    | change_me_replication    | Streaming replication|
| ignition_user | change_me_ignition       | Ignition connection  |

Database: `ignition`

---

## 1. Prerequisites

- Docker Engine and Docker Compose v2 (`docker compose version`)
- Ports 5433 and 5434 free on the host

---

## 2. Start the cluster

```bash
cd pg-replication-docker
docker compose up -d
```

Watch the replica take its base backup and start:

```bash
docker compose logs -f pg-replica
```

Expected messages: `Waiting for pg-primary...`, then `Taking base backup from pg-primary...`, then `Starting standby...`. Press Ctrl+C to stop following the logs. The containers keep running.

**What happens on first start**

- `pg-primary` runs `primary-init/01-replication.sh` once, when its data volume is empty. This creates the roles and adds the replication rule to `pg_hba.conf`.
- `pg-replica` waits until the primary accepts connections, then runs `pg_basebackup -R`. The `-R` flag writes `standby.signal` and `primary_conninfo`, so the replica starts in standby mode.

---

## 3. Verify replication

### 3.1 On the primary

```bash
docker exec -it pg-primary psql -U postgres -d ignition -c "SELECT pg_is_in_recovery();"
```

Expected: `f`

```bash
docker exec -it pg-primary psql -U postgres -d ignition -c "SELECT client_addr, state, sync_state FROM pg_stat_replication;"
```

Expected: one row with `state = streaming`.

### 3.2 On the replica

```bash
docker exec -it pg-replica psql -U postgres -d ignition -c "SELECT pg_is_in_recovery();"
```

Expected: `t`

```bash
docker exec -it pg-replica psql -U postgres -d ignition -c "SELECT status, sender_host FROM pg_stat_wal_receiver;"
```

Expected: `status = streaming`, `sender_host` set to the primary's address.

### 3.3 Show data flowing

```bash
docker exec -it pg-primary psql -U postgres -d ignition -c "CREATE TABLE repl_demo (id serial PRIMARY KEY, note text); INSERT INTO repl_demo (note) VALUES ('hello from primary');"
```

```bash
docker exec -it pg-replica psql -U postgres -d ignition -c "SELECT * FROM repl_demo;"
```

You should see the row. Then try a write on the replica, which should fail:

```bash
docker exec -it pg-replica psql -U postgres -d ignition -c "INSERT INTO repl_demo (note) VALUES ('should fail');"
```

Expected: `ERROR: cannot execute INSERT in a read-only transaction`

Clean up:

```bash
docker exec -it pg-primary psql -U postgres -d ignition -c "DROP TABLE repl_demo;"
```

---

## 4. Connect Ignition

Ignition should use the two-host URL, with `targetServerType=primary` so the driver only connects to a writable server.

If Ignition runs on the Docker host, use the published ports:

| Setting     | Value |
|-------------|-------|
| Connect URL | `jdbc:postgresql://localhost:5433,localhost:5434/ignition` |
| Username    | `ignition_user` |
| Password    | `change_me_ignition` |
| Extra properties | `autosave=always;cleanupSavepoints=true;targetServerType=primary` |

If Ignition runs in a container on the same Compose network, use the service names and internal port instead: `jdbc:postgresql://pg-primary:5432,pg-replica:5432/ignition`. Add Ignition to `pgnet` in that case.

The driver tries the hosts in order and connects to the one that accepts writes. Before any failover, that's `pg-primary`.

---

## 5. Failover test

### 5.1 Simulate the primary failing

```bash
docker stop pg-primary
```

Ignition's primary datasource will fault or reconnect, depending on the timing. The replica keeps running and stays in standby.

### 5.2 Promote the replica

PostgreSQL does not promote automatically. Promote it manually:

```bash
docker exec -it pg-replica psql -U postgres -d ignition -c "SELECT pg_promote();"
```

Expected: `t`

Confirm it's now writable:

```bash
docker exec -it pg-replica psql -U postgres -d ignition -c "SELECT pg_is_in_recovery();"
```

Expected: `f`

Test a write:

```bash
docker exec -it pg-replica psql -U postgres -d ignition -c "CREATE TABLE after_failover (id int); DROP TABLE after_failover;"
```

### 5.3 Confirm Ignition reconnects

The multi-host URL now connects to `pg-replica`, because `pg-primary` is down and `pg-replica` accepts writes. Check the datasource status in the Ignition gateway and run a write from a tag or script.

---

## 6. Failback

Do not restart the old primary as a primary. It has diverged from the new primary. Rebuild it as a standby from the new primary:

```bash
docker compose stop pg-replica pg-primary
docker compose down -v
docker compose up -d
```

`down -v` removes the volumes, so the primary is initialized again. This is a full reset. It is fine for a demo, but it discards the data.

For a real failback, keep the data, make the current primary the source, and rebuild the old primary with `pg_basebackup`, as described in the VM guide, section 7.1.

---

## 7. Reset the demo

```bash
docker compose down -v
docker compose up -d
```

The init script only runs on an empty volume, so `down -v` is required to re-create the roles.

---

## 8. Troubleshooting

| Symptom | Check |
|---------|-------|
| Replica keeps logging `Waiting for pg-primary...` | `docker compose ps`, then `docker compose logs pg-primary` |
| `pg_basebackup: error: ... password authentication failed` | `REPL_PASSWORD` in `docker-compose.yml` must match the role created in `01-replication.sh`. Run `docker compose down -v` after changing it. |
| Replica exits with a non-empty data directory error | A previous run left partial data. Run `docker compose down -v`, then start again. |
| `pg_stat_replication` returns no rows | The replication rule is missing from `pg_hba.conf`. Check `docker exec pg-primary tail -n 3 /var/lib/postgresql/data/pg_hba.conf`. |
| Ignition datasource faults with both hosts read-only | Neither host accepts writes. Promote the replica (section 5.2). |
| Ignition URL can't reach containers | Use the published ports from the host, or put Ignition on `pgnet`. |

---

## 9. Quick reference

| Task | Command |
|------|---------|
| Start | `docker compose up -d` |
| Stop (keep data) | `docker compose down` |
| Reset everything | `docker compose down -v` |
| Logs | `docker compose logs -f pg-replica` |
| Is primary a standby? | `docker exec pg-primary psql -U postgres -tAc "SELECT pg_is_in_recovery();"` |
| Is replica a standby? | `docker exec pg-replica psql -U postgres -tAc "SELECT pg_is_in_recovery();"` |
| Replication status | `docker exec pg-primary psql -U postgres -c "SELECT * FROM pg_stat_replication;"` |
| Promote replica | `docker exec pg-replica psql -U postgres -c "SELECT pg_promote();"` |
