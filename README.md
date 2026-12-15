# PostgreSQL + WAL-G Auto-Backup & Disaster Recovery for Docker Swarm

A drop-in PostgreSQL Docker image pre-configured with **WAL-G** for continuous Point-in-Time Recovery (PITR) backups to any S3-compatible storage (Garage, MinIO, AWS S3, Cloudflare R2), an **S3 distributed cluster lock with self-fencing**, and **zero-touch automated restoration** when a container or Swarm node dies.

## How It Works

1. **S3 Distributed Lock & Self-Fencing:** On startup, the container acquires a lease lock (`cluster_lock.json`) in your S3 prefix via `s3_lock.py` and renews it on a heartbeat. If the lock is lost or S3 becomes unreachable beyond `WALG_LOCK_TTL`, the watchdog fences the container immediately (`SIGQUIT`/`SIGTERM` to PostgreSQL) and `archive_command` blocks any WAL pushes to prevent split-brain corruption.
2. **Cold Start (No Backup in S3):** If local `PGDATA` is empty and no backups exist in your S3 bucket, the container initializes a fresh database (preserving `POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_DB`, and `/docker-entrypoint-initdb.d/*`) and pushes an initial base backup to S3 once ready.
3. **Continuous Archiving:** Every transaction (WAL segment) is compressed with `lz4` and streamed to S3 (forced at least every 60 seconds by default via `archive_timeout`).
4. **Node Crash / Failover Recovery:** When Docker Swarm reschedules the container onto another node (or onto a node with stale local disk), the entrypoint compares the local `.state_id` against the S3 lock. Stale local `PGDATA` is wiped automatically, `wal-g backup-fetch LATEST` restores the latest base backup, and PostgreSQL replays all archived WAL segments up to the moment of failure before resuming normal operation.
5. **Automated Retention:** A background worker takes a full base backup every 24 hours (`WALG_BACKUP_INTERVAL`) and retains the latest 7 full backups (`WALG_RETENTION_COUNT`).

---

## Quick Start (Docker Swarm)

### 1. Prepare Your S3 Bucket
Create a bucket (e.g., `postgres-backups`) in your S3 provider (Garage, MinIO, AWS) and generate an Access Key ID and Secret Access Key with read/write permissions.

### 2. Deploy the Stack
Create a `docker-compose.yml` file:

```yaml

services:
  postgres:
    image: ghcr.io/pawsfunctions/postgres-walg-s3:ChangeMe
    environment:
      POSTGRES_USER: admin
      POSTGRES_PASSWORD: supersecretpassword
      POSTGRES_DB: appdb
      PGDATA: /var/lib/postgresql/data/pgdata

      # WAL-G S3 Settings
      WALG_S3_PREFIX: "s3://postgres-backups/myproject"
      AWS_ENDPOINT: "http://host.docker.internal:3900"
      AWS_ACCESS_KEY_ID: "GKxxxxxxxxxxxxxxxxxxxx"
      AWS_SECRET_ACCESS_KEY: "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
      AWS_REGION: "garage"
      AWS_S3_FORCE_PATH_STYLE: "true"
      WALG_COMPRESSION_METHOD: "lz4"

    volumes:
      - /var/lib/myproject/pgdata:/var/lib/postgresql/data

    extra_hosts:
      - "host.docker.internal:host-gateway"

    deploy:
      replicas: 1
      restart_policy:
        condition: any
        delay: 30s
```

Deploy to your Swarm:
```bash
docker stack deploy -c docker-compose.yml mydb
```

## Available Image Tags

Always pin a major PostgreSQL version (`pg15`, `pg16`, `pg17`) in production so an update to `:latest` does not trigger an incompatible major version upgrade against your existing S3 backups.

* `ghcr.io/pawsfunctions/postgres-walg-s3:pg17` (`latest`)
* `ghcr.io/pawsfunctions/postgres-walg-s3:pg16`
* `ghcr.io/pawsfunctions/postgres-walg-s3:pg15`

---

## Environment Variables

| Variable | Default | Description |
| :--- | :--- | :--- |
| `WALG_S3_PREFIX` | *(Required)* | S3 destination path (e.g., `s3://bucket-name/db-folder`). |
| `AWS_ENDPOINT` | *(Unset)* | Custom S3 endpoint URL (e.g., `http://host.docker.internal:3900` or `https://s3.example.com`). Leave unset for AWS S3. |
| `AWS_ACCESS_KEY_ID` | *(Required)* | S3 Access Key. |
| `AWS_SECRET_ACCESS_KEY` | *(Required)* | S3 Secret Key. |
| `AWS_REGION` | `us-east-1` | S3 region name (use `garage` for Garage S3). |
| `AWS_S3_FORCE_PATH_STYLE` | `false` | Set to `"true"` for Garage, MinIO, or local IP endpoints. |
| `WALG_COMPRESSION_METHOD` | `lz4` | Compression algorithm (`lz4`, `zstd`, `brotli`). |
| `WALG_ARCHIVE_TIMEOUT` | `60` | Max seconds before forcing a WAL segment push to S3. |
| `WALG_BACKUP_INTERVAL` | `86400` | Seconds between full base backups (default: 24 hours). |
| `WALG_RETENTION_COUNT` | `7` | Number of full base backups to retain in S3. |
| `WALG_LOCK_TTL` | `30` | Seconds before an unrenewed S3 cluster lock expires and another node may take over. |
| `HEARTBEAT_INTERVAL` | `10` | Seconds between S3 `cluster_lock.json` heartbeat updates (increase on metered S3; must be lower than `WALG_LOCK_TTL`). 
| `POSTGRES_EXTRA_CONFIG` | *(Empty)* | Inline PostgreSQL config lines written to `/etc/postgresql/env_custom.conf` on startup. |
| `POSTGRES_EXTRA_DBS` | *(Empty)* | Comma-separated `db:user:password` entries created on cold start and ensured after restore/boot (e.g., `analytics:analytics_user:pass123,billing:billing_user:pass456`). |
| `POSTGRES_INITDB_ARGS` | `--data-checksums` | Extra arguments passed to `initdb` on initial cluster creation. |

---

## Multiple Databases & Users (`POSTGRES_EXTRA_DBS`)

To provision additional databases and users beyond the primary `POSTGRES_DB` / `POSTGRES_USER`, set `POSTGRES_EXTRA_DBS` using comma-separated `db:user:password` entries:

```yaml
    environment:
      POSTGRES_EXTRA_DBS: "analytics:analytics_user:pass123,billing:billing_user:pass456"
```

* **Cold Start:** Roles and databases are created synchronously before PostgreSQL opens port `5432`, and are included in the initial base backup pushed to S3.
* **Restore / Reboot:** After S3 WAL recovery completes (`pg_is_in_recovery() = false`), the entrypoint idempotently verifies every entry in `POSTGRES_EXTRA_DBS`, creating any missing roles or databases, granting database privileges, and syncing passwords.
* **Special characters:** Passwords containing colons (`:`) or quotes are supported safely; omit the password (`db:user:` or `db:user`) to create/update a `LOGIN` role without modifying its password.

---

## Custom PostgreSQL Configuration

The entrypoint regenerates `$PGDATA/postgresql.auto.conf` on every boot with WAL-G settings followed by two optional include files:

```ini
include_if_exists = '/etc/postgresql/env_custom.conf'
include_if_exists = '/etc/postgresql/custom.conf'
```

You can supply custom PostgreSQL settings in three ways:

### Option 1: Inline Environment Variable (`POSTGRES_EXTRA_CONFIG`)
Useful for quick tuning directly in `docker-compose.yml`:

```yaml
    environment:
      POSTGRES_EXTRA_CONFIG: |
        max_connections = 200
        shared_buffers = 512MB
        work_mem = 16MB
        effective_cache_size = 1536MB
```

### Option 2: Mount a Config File (`/etc/postgresql/custom.conf`)
Useful for larger configs or Docker Swarm `configs:`:

```yaml
    volumes:
      - /var/lib/myproject/pgdata:/var/lib/postgresql/data
      - ./custom.conf:/etc/postgresql/custom.conf:ro
```

Or using Docker Swarm `configs`:

```yaml
    configs:
      - source: pg_custom_conf
        target: /etc/postgresql/custom.conf
```

### Option 3: Command-Line Flags
You can also pass `-c` flags directly via `command:` (highest precedence):

```yaml
    command: -c max_connections=200 -c log_min_duration_statement=500
```

### Precedence & Notes
* **Load order:** `postgresql.conf` → WAL-G settings in `postgresql.auto.conf` → `/etc/postgresql/env_custom.conf` (`POSTGRES_EXTRA_CONFIG`) → `/etc/postgresql/custom.conf` → CLI `-c` flags.
* **Do not override WAL-G parameters:** Avoid setting `wal_level`, `archive_mode`, `archive_command`, or `restore_command` in custom configs unless you intend to replace WAL-G's archiving/fencing behavior.
* **`ALTER SYSTEM` is not persistent:** Because `$PGDATA/postgresql.auto.conf` is rewritten on every container start to keep the active `$INSTANCE_ID` in `archive_command`, put persistent PostgreSQL tuning in `POSTGRES_EXTRA_CONFIG` or `/etc/postgresql/custom.conf`.

---

## Important Swarm Rules

1. **Always keep `replicas: 1`**: While the S3 lease lock (`s3_lock.py`) and self-fencing prevent concurrent writes during failover, running `replicas > 1` will cause standby containers to wait for lease expiry or kill each other.
2. **Do NOT use network/synced folders for `PGDATA`**: Never mount `PGDATA` on Syncthing, GlusterFS, or NFS. Always use local node storage—S3 handles the cross-node state replication.
3. **Subdirectory for `PGDATA`**: Always set `PGDATA` to a subfolder inside your mounted volume (e.g., `/var/lib/postgresql/data/pgdata`) so root volume metadata (`lost+found`) does not trick the container into thinking a database already exists.

---

# **⚠️ S3 API Request Usage Disclaimer (Self-Hosted S3 Recommended)**
 This image is designed primarily for **self-hosted S3-compatible storage** (such as **Garage**, **MinIO**, or **Ceph**) where API requests are free and local.

 To provide split-brain fencing and continuous Point-in-Time Recovery (PITR), the container performs frequent S3 API calls (`GET` + `PUT` requests every **10 seconds** for `cluster_lock.json` heartbeats, plus `GET` / `PUT` / `LIST` requests on every WAL segment push). On metered cloud S3 providers (e.g., AWS S3, Cloudflare R2, Backblaze B2), default settings generate **~520,000+ heartbeat requests per month per container** in addition to WAL uploads.

 **If using a metered cloud S3 provider:**
 * Monitor your S3 API request metrics (`Class A` / `Class B` operations).
 * Increase `WALG_ARCHIVE_TIMEOUT` (e.g., `300` or `600` seconds) to reduce WAL rotation frequency.
 * Increase `HEARTBEAT_INTERVAL` and `WALG_LOCK_TTL` (e.g., `30`s heartbeat / `90`s TTL) to reduce lock polling frequency.

---

## <div style="color: red">⚠️ Warning: Test Failure Scenarios Before Going Live</div>

> **CRITICAL:** Never run these chaos tests against a production database or a live `WALG_S3_PREFIX`. Always test using a dedicated staging bucket/prefix (e.g., `s3://postgres-backups/staging-test`) to verify your S3 credentials, network latency, and `WALG_LOCK_TTL` timing.

Before relying on this setup in production, verify all **4 disaster recovery scenarios** in a test stack:

### 1. Verify Initial Backup & WAL Archiving
1. Deploy your test stack and insert sample rows into a test table.
2. Wait longer than your `WALG_ARCHIVE_TIMEOUT` (default `60s`–`180s`).
3. Confirm a base backup and WAL files exist in S3:
   ```bash
   docker exec -it <container_id> gosu postgres wal-g backup-list
   ```

### 2. Simulate Hard Container / Node Crash (`docker kill`)
1. Force-kill the running container abruptly (simulating power loss or kernel panic):
   ```bash
   docker kill <container_id>
   ```
2. Watch Docker Swarm reschedule the task onto another node:
   * The new container waits until `WALG_LOCK_TTL` expires, acquires `cluster_lock.json`, runs `wal-g backup-fetch LATEST`, replays archived WAL segments, and boots.
   * Query your test table on the new container to confirm zero committed data was lost.

### 3. Simulate Node Bounce (Stale Local Volume Wipe)
1. After failover to Node 2, insert new rows on Node 2 and wait for `WALG_ARCHIVE_TIMEOUT`.
2. Drain Node 2 (`docker node update --availability drain <node2>`) and bring Node 1 back so Swarm schedules the container back onto Node 1 (which still has its old local `PGDATA` folder).
3. Verify logs show:
   `Local PGDATA is stale. Wiping local directory...`
4. Confirm Node 1 wipes its stale disk, restores from S3, and contains the rows written on Node 2.

### 4. Verify S3 Credentials & Network Resilience
* Temporarily block S3 access or test a node reboot to ensure `WALG_LOCK_TTL` is tuned higher than your worst-case S3 network hiccup (e.g., `30s`–`60s`), preventing false-positive self-fencing (`kill -9 1`) during brief network spikes.

---

## Help us improve

please report any issue you find in [Issues](https://github.com/pawsfunctions/postgres-walg-s3/issues).

### Please star this repo if you find it useful.