# PostgreSQL Streaming Replication in Docker: KT Runbook

This runbook runs a primary and a replica as Docker containers on one host, then shows failover to the replica and how Ignition connects to both.

This setup is for demonstration and training.

## Project layout

```
pg-replication-docker/
├── docker-compose.yml
├── primary-init/
│   └── 01-replication.sh      # creates replicator and ignition_user roles, allows replication
├── primary-entrypoint.sh      # runs start-guard.sh, then the normal postgres entrypoint
├── start-guard.sh             # refuses to start an old primary if the other server was promoted
├── replica-entrypoint.sh      # takes a base backup on first start, then runs as standby
├── failover-monitor.sh        # runs on the standby; promotes it locally if the primary goes down
├── vm/failover-monitor.service  # systemd unit for the same script on a standby VM
├── vm/postgresql-guard.conf   # systemd drop-in that runs start-guard.sh before PostgreSQL starts
└── vm/rebuild-standby.sh      # failback: rebuilds the old primary VM as a standby of the new primary
```

| Container  | Role                                   | Host port | Container port |
|------------|----------------------------------------|-----------|----------------|
| pg-primary | Primary                                | 5433      | 5432           |
| pg-replica | Standby (also runs failover-monitor.sh) | 5434      | 5432           |

Only PostgreSQL runs in Docker. Ignition is not part of the stack; section 4 only documents the connection properties you would enter in an external Ignition gateway.

Usernames, passwords and the database name are set in `.env` (git-ignored; `.env.example` is a committed template). Compose reads it automatically. Defaults, to change for anything real:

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

All queries in this runbook are run in DBeaver. Docker commands are used only to start, stop and watch the containers.

### 3.0 Create the DBeaver connections

Create two PostgreSQL connections (Database > New Database Connection > PostgreSQL), one per server:

| Setting  | Primary connection | Replica connection |
|----------|--------------------|--------------------|
| Name     | `pg-primary`       | `pg-replica`       |
| Host     | `localhost`        | `localhost`        |
| Port     | `5433`             | `5434`             |
| Database | `ignition`         | `ignition`         |
| Username | `postgres`         | `postgres`         |
| Password | `change_me_postgres` | `change_me_postgres` |

Use the values from `.env` if you changed them. Click **Test Connection**, then open an SQL editor on each connection (SQL Editor > New SQL script, or Ctrl+]). Keep both editors open side by side so you can run a change on the primary and read it back on the replica.

DBeaver runs in auto-commit mode by default, so each statement is committed as you run it. Run a statement with Ctrl+Enter, or a whole script with Alt+X.

### 3.1 On the primary

Run in the `pg-primary` editor:

```sql
SELECT pg_is_in_recovery();
```

Expected: `false`

```sql
SELECT client_addr, state, sync_state FROM pg_stat_replication;
```

Expected: one row with `state = streaming`.

### 3.2 On the replica

Run in the `pg-replica` editor:

```sql
SELECT pg_is_in_recovery();
```

Expected: `true`

```sql
SELECT status, sender_host FROM pg_stat_wal_receiver;
```

Expected: `status = streaming`, `sender_host` set to the primary's address.

### 3.3 Show INSERT, UPDATE and DELETE replicating

Run each change in the **primary** editor, then read it back in the **replica** editor. Replication is near-instant.

Create the table and INSERT (primary):

```sql
CREATE TABLE repl_demo (id serial PRIMARY KEY, note text);
INSERT INTO repl_demo (note) VALUES ('row 1'), ('row 2'), ('row 3');
```

Read it back (replica):

```sql
SELECT * FROM repl_demo ORDER BY id;
```

Expected: three rows on the replica.

UPDATE (primary), then SELECT (replica):

```sql
UPDATE repl_demo SET note = 'row 2 (updated)' WHERE id = 2;
```

```sql
SELECT * FROM repl_demo ORDER BY id;
```

Expected: row 2 shows the new text.

DELETE (primary), then SELECT (replica):

```sql
DELETE FROM repl_demo WHERE id = 3;
```

```sql
SELECT * FROM repl_demo ORDER BY id;
```

Expected: row 3 is gone.

Now try a write in the **replica** editor, which should fail:

```sql
INSERT INTO repl_demo (note) VALUES ('should fail');
```

Expected: `ERROR: cannot execute INSERT in a read-only transaction`

Leave `repl_demo` in place for the failover test in section 5. Drop it when finished (primary):

```sql
DROP TABLE repl_demo;
```

### 3.4 Which server is the standby?

Run on each connection:

```sql
SELECT pg_is_in_recovery();
```

`true` means the server is in recovery (a read-only standby). `false` means it accepts writes (a primary).

To confirm which server a DBeaver editor is connected to, and whether it is a standby, in one result:

```sql
SELECT inet_server_addr() AS server_ip, pg_is_in_recovery() AS in_recovery;
```

---

## 4. Ignition connection properties (reference only)

Ignition is not run in this stack. If you point an external Ignition gateway at these containers, Ignition should use the two-host URL, with `targetServerType=primary` so the driver only connects to a writable server.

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

PostgreSQL does not promote a standby by itself. `failover-monitor.sh` does it. **It runs on the standby**, inside the `pg-replica` container in this demo. It checks the primary with `pg_isready` every 2 seconds and, after 3 consecutive failures (about 6 seconds), runs `pg_ctl promote` on the local data directory. It promotes once and then exits. Tune `CHECK_INTERVAL` and `FAIL_THRESHOLD` in `docker-compose.yml`.

### Where the monitor runs on the two Linux VMs

| Option | Verdict |
|--------|---------|
| On the **standby VM** (as the `postgres` user) | **Use this.** It survives a primary outage, and promotion is local, so it needs no password or remote access to the standby. |
| On the primary VM | Do not. It dies with the primary, so it can never promote. |
| On a third (witness) VM | Safer, because it can tell "primary down" from "standby cut off from the network". It then needs remote promotion (`SELECT pg_promote()` as a superuser over the network). |

#### `vm/failover-monitor.service`: running the monitor as a service on a VM

[vm/failover-monitor.service](vm/failover-monitor.service) is a systemd unit file. It is for the VM installation only; the Docker demo does not use it.

In Docker, `replica-entrypoint.sh` starts the monitor inside the `pg-replica` container. A VM has no such entrypoint, so systemd starts the script and keeps it running instead. The unit:

- starts the monitor at boot, after `postgresql.service`
- runs it as the `postgres` user, which needs local socket access and permission to run `pg_ctl promote` on the data directory
- holds the settings in `Environment=` lines: `PRIMARY_HOST` (the primary VM's IP), `PGDATA`, `PG_BIN`, `CHECK_INTERVAL` and `FAIL_THRESHOLD`
- uses `Restart=on-failure`, so it is not restarted after it exits cleanly following a promotion. Restarting it would re-arm the monitor on a server that is now the primary.

Install on the **standby VM only**:

```bash
sudo install -m 0755 failover-monitor.sh /usr/local/bin/failover-monitor.sh
sudo cp vm/failover-monitor.service /etc/systemd/system/
# edit PRIMARY_HOST, PGDATA and PG_BIN in the unit for your distribution
sudo systemctl daemon-reload
sudo systemctl enable --now failover-monitor
journalctl -u failover-monitor -f      # watch its output
```

The monitor uses the local socket to check `pg_is_in_recovery()`, so the `postgres` OS user must be able to connect locally (the default on Debian and RHEL packages).

### Fencing and the start guard (keeping the old primary read-only)

Two guards stop the old primary from becoming a second writable server:

1. **Fencing in the monitor (`FENCE_CMD`).** Before promoting, the monitor can run a command that stops the old primary, so the two are never writable at once. On VMs this is an SSH `pg_ctl stop -m immediate`, a hypervisor power-off (strongest), or a firewall block. Set `FENCE_REQUIRED=true` to refuse to promote unless fencing succeeds, or `false` to promote anyway when the primary is unreachable. Examples are in [vm/failover-monitor.service](vm/failover-monitor.service). It is empty in the Docker demo, because the replica container cannot stop another container.
2. **Start guard (`start-guard.sh`).** Fencing cannot reach a server that is down, and a down server can come back later. The guard runs before PostgreSQL starts. If the other server is reachable and read-write, and this server is not already a configured standby (no `standby.signal`), it **refuses to start** and tells you to rebuild it first. A rebuilt standby (see section 6) starts normally. If the peer is unreachable or the check cannot log in, the server is allowed to start (fail-open), so one dead server never blocks the other.

In the demo, the guard runs in `primary-entrypoint.sh`. After the failover test, run `docker start pg-primary` and then `docker logs pg-primary`: it exits with `REFUSING TO START`. On the VMs, install [vm/postgresql-guard.conf](vm/postgresql-guard.conf) as a systemd drop-in on **both** VMs, with `PEER_HOST` set to the other VM. The check logs in as the replication role to the peer's `postgres` database, so allow that in the peer's `pg_hba.conf` and store the password in `~postgres/.pgpass` (mode 0600). Test it: if the password is wrong, the guard silently allows the start.

These guards reduce split-brain risk but do not remove it. A primary that is alive but cut off from the network when the standby promotes, with `FENCE_REQUIRED=false`, still accepts writes from clients that can reach it. For production, use fencing that cannot fail silently (hypervisor power-off with `FENCE_REQUIRED=true`), or Patroni or repmgr.

### 5.1 Simulate the primary failing

In one terminal, follow the monitor (its output is in the replica's log):

```bash
docker compose logs -f pg-replica
```

In another, stop the primary:

```bash
docker stop pg-primary
```

Expected monitor output: `Primary check failed (1/3)`, `(2/3)`, `(3/3)`, then `Promoting pg-replica...` and `Promotion complete`.

### 5.2 Confirm the promotion

Automatic. After the monitor promotes the replica, DBeaver's `pg-replica` connection may still be using its old session. Right-click it and choose **Invalidate/Reconnect**, then run in the `pg-replica` editor:

```sql
SELECT pg_is_in_recovery();
```

Expected: `false` (it was `true` before the failover).

To promote by hand instead of waiting for the monitor, run in the `pg-replica` editor:

```sql
SELECT pg_promote();
```

Expected: `true`

Confirm the data from before the failover survived, and test a write (replica):

```sql
SELECT * FROM repl_demo ORDER BY id;
INSERT INTO repl_demo (note) VALUES ('written after failover');
```

The `pg-primary` connection will show a connection error while that container is stopped. This is expected.

### 5.3 Confirm Ignition reconnects

The multi-host URL now connects to `pg-replica`, because `pg-primary` is down and `pg-replica` accepts writes. Check the datasource status in the Ignition gateway and run a write from a tag or script.

---

## 6. Failback

Do not restart the old primary as a primary. It has diverged from the new primary. The start guard enforces this: `docker start pg-primary` will exit with `REFUSING TO START` while the replica is the writable server. Rebuild it as a standby from the new primary:

```bash
docker compose stop pg-replica pg-primary
docker compose down -v
docker compose up -d
```

`down -v` removes the volumes, so the primary is initialized again. This is a full reset. It is fine for a demo, but it discards the data.

For a real failback, keep the data and rebuild the old primary as a standby of the new primary. See the next section.

### Failback on the VMs

**Why replication stops.** After the monitor promotes the standby, it becomes an independent primary. The old primary, when it comes back, is also a primary (it has no `standby.signal`). The two servers have diverged, and nothing reconnects them. Replication only resumes if you rebuild the old primary as a standby of the new one.

**Procedure** (VM A was the primary and failed; VM B was promoted):

1. **Keep VM A out of service.** Do not let clients reach VM A. With `postgresql-guard.conf` installed, VM A also refuses to start as a primary while VM B is writable. On VM A, run `sudo systemctl disable --now postgresql` (or the RHEL name, `postgresql-16`) until it is rebuilt. If VM A is only partitioned, not dead, stop its Postgres first.
2. **Confirm VM B is the primary.** On VM B, `SELECT pg_is_in_recovery();` returns `false`. Point applications (Ignition) at VM B.
3. **Rebuild VM A as a standby of VM B.** Run [vm/rebuild-standby.sh](vm/rebuild-standby.sh) on VM A as root:

   ```bash
   sudo NEW_PRIMARY_HOST=<vm-b-ip> \
        PGDATA=/var/lib/postgresql/16/main PG_BIN=/usr/lib/postgresql/16/bin \
        ./rebuild-standby.sh
   ```

   The script prompts for the replication password, so it does not end up in shell history or in the process list. It passes the password to PostgreSQL tools through a temporary `0600` passfile that is deleted when the script exits.

   It stops Postgres, **moves the old data aside** (it is never deleted, so any rows written to VM A after the failover can be recovered from it), copies VM B with `pg_basebackup -R`, and starts VM A as a standby. Re-enable the service afterwards: `sudo systemctl enable postgresql`.
4. **Verify.** On VM B, `SELECT client_addr, state FROM pg_stat_replication;` shows VM A with `state = streaming`. On VM A, `SELECT pg_is_in_recovery();` returns `true`.
5. **Swap the monitor.** The standby is now VM A, so the monitor belongs on VM A with `PRIMARY_HOST` set to VM B. On VM B, run `sudo systemctl disable --now failover-monitor`. On VM A, install the unit and enable it (section 5). The monitor only ever runs on the current standby.
6. **Fail back to VM A (optional).** Repeat the same steps with the roles reversed: stop VM B's writes, promote VM A (`SELECT pg_promote();`), rebuild VM B as a standby. A planned switch is cleaner than a failover, because you can stop writes first.

**One-time setup that makes this work on the VMs**

- `pg_hba.conf` on **both** VMs must allow the replication user from the other VM's address (`host replication replicator <other-vm-ip>/32 scram-sha-256`). After a role swap, the new primary needs this rule too.
- Both VMs need the same `wal_level`, `max_wal_senders`, `hot_standby` settings, because either can be the primary.
- Store the replication password in `~postgres/.pgpass` on both VMs if you do not want to pass it on the command line.
- Optionally use a **replication slot** for the standby, so the primary keeps WAL while the standby is briefly down. Monitor disk use, because a slot for a standby that never returns fills the primary's disk.
- If you want faster failback on a large database, `pg_rewind` can re-sync the old primary without a full copy. It needs `wal_log_hints = on` (or data checksums) on the old primary **before** the failure. `rebuild-standby.sh` uses a full `pg_basebackup` because it always works.

**Preventing split brain.** The monitor cannot stop an old primary that is still running but unreachable. For production, add fencing: power off or isolate the old primary through the hypervisor or a load balancer before promoting, or use Patroni or repmgr, which handle this.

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
| `pg_basebackup: error: ... password authentication failed` | Check `REPL_USER` and `REPL_PASSWORD` in `.env`; the role is created from them on first start. Run `docker compose down -v` after changing it. |
| Replica exits with a non-empty data directory error | A previous run left partial data. Run `docker compose down -v`, then start again. |
| `pg_stat_replication` returns no rows | The replication rule is missing from `pg_hba.conf`. In DBeaver on the primary, run `SELECT line_number, type, database, user_name, auth_method FROM pg_hba_file_rules;` and look for a `replication` row for the replication user. |
| Ignition datasource faults with both hosts read-only | Neither host accepts writes. Look for `[failover-monitor]` lines in `docker compose logs pg-replica`, or promote the replica by hand (section 5.2). |
| Monitor never promotes | It only arms after seeing the primary up once, and it exits after one promotion. Restart the replica (`docker compose restart pg-replica`) to re-arm it. On a VM: `systemctl restart failover-monitor`. |
| Failover monitor says `Cannot reach pg-replica` | The replica is down or still starting. Check `docker compose logs pg-replica`. |
| Ignition URL can't reach containers | Use the published ports from the host, or put Ignition on `pgnet`. |

---

## 9. Quick reference

| Task | Command |
|------|---------|
| Start | `docker compose up -d` |
| Stop (keep data) | `docker compose down` |
| Reset everything | `docker compose down -v` |
| Logs | `docker compose logs -f pg-replica` |
| Is this server a standby? (DBeaver, either connection) | `SELECT pg_is_in_recovery();` |
| Replication status (DBeaver, primary) | `SELECT * FROM pg_stat_replication;` |
| Promote replica (DBeaver, replica) | `SELECT pg_promote();` |
| Simulate primary failure | `docker stop pg-primary` |
