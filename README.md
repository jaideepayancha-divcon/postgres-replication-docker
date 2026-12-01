# PostgreSQL Streaming Replication in Docker: KT Runbook

This runbook runs a primary and a replica as Docker containers on one host, then shows a manual failover to the replica and how Ignition connects to both.

This setup is for demonstration and training.

## Project layout

```
pg-replication-docker/
├── docker-compose.yml
├── primary-init/
│   └── 01-replication.sh      # creates replicator and ignition_user roles, allows replication
└── replica-entrypoint.sh      # takes a base backup on first start, then runs as standby
```

| Container  | Role                                   | Host port | Container port |
|------------|----------------------------------------|-----------|----------------|
| pg-primary | Primary                                | 5433      | 5432           |
| pg-replica | Standby                                | 5434      | 5432           |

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

Create the `.env` file from the template first. `.env` is git-ignored, so it does not exist after a fresh clone, and `docker compose` needs it for the usernames, passwords and database name:

```bash
cd pg-replication-docker
cp .env.example .env
```

Edit `.env` if you want different passwords, then start the cluster:

```bash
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

## 5. Failover: promote the replica manually

Failover is **manual**. Nothing promotes the standby or demotes the old primary automatically. An operator confirms the primary is really down and then promotes the standby. This avoids a script promoting the standby when the primary is only briefly unreachable, which would leave two writable servers (split brain).

### 5.1 Simulate the primary failing (demo)

```bash
docker stop pg-primary
```

The `pg-primary` connection in DBeaver now shows a connection error. The `pg-replica` connection still works but stays read-only.

### 5.2 Before you promote: check the primary is really down

Promote only when you are sure the primary has failed. If the old primary is still running when you promote, you will have two writable servers.

- Check from the standby that the primary does not answer. On a VM: `pg_isready -h <primary-ip> -p 5432`.
- If the primary VM is reachable but PostgreSQL is misbehaving, stop it first: `sudo systemctl stop postgresql`.
- If the primary VM is unreachable (power or network failure), make sure it cannot come back on its own with writes enabled. Disable the PostgreSQL service there when you can (`sudo systemctl disable postgresql`), or power the VM off from the hypervisor.

### 5.3 Promote the replica

Run in the `pg-replica` DBeaver editor (demo), or in `psql` on the standby VM:

```sql
SELECT pg_promote();
```

Expected: `true`

On a VM you can also promote from the shell, as the `postgres` user:

```bash
sudo -u postgres /usr/lib/postgresql/16/bin/pg_ctl promote -D /var/lib/postgresql/16/main   # Debian/Ubuntu
sudo -u postgres /usr/pgsql-16/bin/pg_ctl promote -D /var/lib/pgsql/16/data                 # RHEL/Rocky
```

If DBeaver is still using the old session, right-click the `pg-replica` connection and choose **Invalidate/Reconnect**. Then confirm the server is writable:

```sql
SELECT pg_is_in_recovery();
```

Expected: `false` (it was `true` before the promotion).

Confirm the data from before the failover survived, and test a write (replica):

```sql
SELECT * FROM repl_demo ORDER BY id;
INSERT INTO repl_demo (note) VALUES ('written after failover');
```

Promotion is permanent. The server will not go back to read-only by itself, and it no longer follows the old primary.

### 5.4 Confirm Ignition reconnects

The multi-host URL now connects to `pg-replica`, because `pg-primary` is down and `pg-replica` accepts writes. Check the datasource status in the Ignition gateway and run a write from a tag or script.

---

## 6. When the old primary comes back: restore replication

**Why replication stops.** After promotion the replica is an independent primary. The old primary, when it starts again, is also a primary: it has no `standby.signal`, and its data has diverged from the new primary. Nothing reconnects the two, so replication does not resume by itself, and writes to the old primary would never reach the new one.

**Rule:** do not start the old primary as it is. Rebuild it as a standby of the new primary. The new primary keeps serving applications the whole time.

After the rebuild the roles are swapped: the old replica is the primary, and the old primary is the standby. They can stay that way. Ignition's two-host URL with `targetServerType=primary` connects to whichever server is writable.

### 6.1 Demo (Docker): keep the data and rebuild `pg-primary` as a standby

`pg-replica` is now the primary. These steps copy its data into the `pg-primary` volume and start `pg-primary` as its standby. The old contents of the `pg-primary` volume are deleted, so any rows written only there are lost.

1. Make sure `pg-primary` is stopped:

   ```bash
   docker stop pg-primary
   ```

2. Empty its data volume and copy the new primary into it with `pg_basebackup -R`:

   ```bash
   docker compose run --rm --no-deps --entrypoint bash pg-primary -c 'find /var/lib/postgresql/data -mindepth 1 -delete && PGPASSWORD="$REPL_PASSWORD" gosu postgres pg_basebackup -h pg-replica -p 5432 -U "$REPL_USER" -D /var/lib/postgresql/data -Fp -Xs -P -R'
   ```

   `-R` writes `standby.signal` and `primary_conninfo`, so the server starts as a standby that streams from `pg-replica`.

3. Start it:

   ```bash
   docker compose up -d pg-primary
   ```

4. Verify in DBeaver. On `pg-replica` (now the primary):

   ```sql
   SELECT client_addr, state FROM pg_stat_replication;
   ```

   Expected: one row with `state = streaming`. On `pg-primary` (now the standby):

   ```sql
   SELECT pg_is_in_recovery();
   ```

   Expected: `true`. Then insert a row on `pg-replica` and read it back on `pg-primary` as in section 3.3 (the roles are swapped).

If you do not need to keep the data, `docker compose down -v` followed by `docker compose up -d` resets the demo to the original layout (section 7).

### 6.2 VMs: rebuild the old primary (VM A) as a standby of the new primary (VM B)

Run these on **VM A**. Use your distribution's paths (Debian/Ubuntu: `PGDATA=/var/lib/postgresql/16/main`, `PG_BIN=/usr/lib/postgresql/16/bin`; RHEL/Rocky: `PGDATA=/var/lib/pgsql/16/data`, `PG_BIN=/usr/pgsql-16/bin`).

1. **Confirm VM B is the primary and healthy.** On VM B, `SELECT pg_is_in_recovery();` returns `false`, and applications are using it.
2. **Make sure PostgreSQL is stopped on VM A and will not auto-start:**

   ```bash
   sudo systemctl stop postgresql
   sudo systemctl disable postgresql
   ```

   On Debian/Ubuntu the clustered service may be `postgresql@16-main`; on RHEL it is `postgresql-16`.
3. **Move the old data aside.** Do not delete it yet. It holds anything written to VM A after the failover that VM B never received.

   ```bash
   export PGDATA=/var/lib/postgresql/16/main
   sudo mv "$PGDATA" "$PGDATA.old-primary.$(date +%Y%m%d)"
   sudo install -d -o postgres -g postgres -m 0700 "$PGDATA"
   ```

4. **Copy VM B into the empty data directory.** `-W` makes `pg_basebackup` prompt for the `replicator` password, so it is not stored in your shell history or in the process list:

   ```bash
   sudo -u postgres /usr/lib/postgresql/16/bin/pg_basebackup \
        -h <vm-b-ip> -p 5432 -U replicator -W \
        -D "$PGDATA" -Fp -Xs -P -R
   ```

   `-R` writes `standby.signal` and `primary_conninfo`, so VM A starts as a standby that streams from VM B.
5. **Start VM A and re-enable the service:**

   ```bash
   sudo systemctl enable --now postgresql
   ```

6. **Verify.** On VM B: `SELECT client_addr, state FROM pg_stat_replication;` shows VM A with `state = streaming`. On VM A: `SELECT pg_is_in_recovery();` returns `true`. Make a change on VM B and confirm it appears on VM A.
7. **Switching back to VM A as the primary (optional).** Do it as a planned switch, not a failover. Stop application writes, confirm VM A has caught up (on VM B, `SELECT client_addr, state, replay_lsn, pg_current_wal_lsn() FROM pg_stat_replication;` shows matching LSNs), stop PostgreSQL on VM B, run `SELECT pg_promote();` on VM A, then rebuild VM B as a standby of VM A with the same steps as above, swapping the roles.

**One-time setup that makes this work on the VMs**

- `pg_hba.conf` on **both** VMs must allow the replication user from the other VM's address (`host replication replicator <other-vm-ip>/32 scram-sha-256`). After a role swap, the new primary needs this rule too.
- Both VMs need the same `wal_level`, `max_wal_senders`, `hot_standby` settings, because either can be the primary.
- On RHEL, `postgresql.conf` and `pg_hba.conf` live inside `PGDATA`, so the base backup also copies VM B's copies. Check them after the copy.
- Optionally use a **replication slot** for the standby, so the primary keeps WAL while the standby is briefly down. Monitor disk use, because a slot for a standby that never returns fills the primary's disk.
- `pg_rewind` can re-sync the old primary without a full copy, which helps on large databases. It needs `wal_log_hints = on` (or data checksums) on the old primary **before** the failure. A full `pg_basebackup` always works.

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
| Ignition datasource faults with both hosts read-only | Neither host accepts writes. Promote the replica (section 5.3). |
| `docker start pg-primary` after a failover | Do not. It starts as a second writable server. Rebuild it as a standby first (section 6.1). |
| Replication not streaming after the old primary returned | It was started without being rebuilt. Rebuild it as a standby of the current primary (section 6). |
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
