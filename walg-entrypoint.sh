#!/bin/bash
set -euo pipefail

# Support passing Postgres flags directly (e.g. `command: -c max_connections=200`)
if [ "$#" -eq 0 ] || [ "${1:0:1}" = '-' ]; then
    set -- postgres "$@"
fi

if [ "$1" != 'postgres' ]; then
    exec "$@"
fi

mkdir -p "$PGDATA" /var/run/postgresql 2>/dev/null || true

if [ "$(id -u)" = "0" ]; then
    # Started as root: fix ownership for postgres user and step down via gosu
    chown -R postgres:postgres "$PGDATA" /var/run/postgresql 2>/dev/null || true
    run_as_pg() {
        gosu postgres "$@"
    }
else
    # Started as a specific non-root UID (e.g., 999 or custom --user 1001:1001)
    # Try to claim ownership if allowed, otherwise verify write permissions
    chown -R "$(id -u):$(id -g)" "$PGDATA" /var/run/postgresql 2>/dev/null || true
    if [ ! -w "$PGDATA" ]; then
        echo "[ERROR] Container is running as UID $(id -u), which cannot write to '$PGDATA'." >&2
        echo "[ERROR] Fix host folder permissions on your Swarm node: chown -R $(id -u):$(id -g) <host_volume_path>" >&2
        exit 1
    fi
    run_as_pg() {
        "$@"
    }
fi

chmod 700 "$PGDATA" 2>/dev/null || true

get_pg_pass() {
    local pass="${POSTGRES_PASSWORD:-}"
    if [ -z "$pass" ] && [ -n "${POSTGRES_PASSWORD_FILE:-}" ] && [ -f "$POSTGRES_PASSWORD_FILE" ]; then
        pass=$(cat "$POSTGRES_PASSWORD_FILE")
    fi
    printf '%s' "$pass"
}


ensure_extra_dbs() {
    local extra_dbs="${POSTGRES_EXTRA_DBS:-}"
    [ -z "$extra_dbs" ] && return 0

    local pg_pass
    pg_pass=$(get_pg_pass)

    local entries raw_entry entry db user pass
    IFS=',' read -ra entries <<< "$extra_dbs"
    for raw_entry in "${entries[@]}"; do
        entry="${raw_entry#"${raw_entry%%[![:space:]]*}"}"
        entry="${entry%"${entry##*[![:space:]]}"}"
        [ -z "$entry" ] && continue

        db=""
        user=""
        pass=""
        IFS=':' read -r db user pass <<< "$entry"
        db="${db#"${db%%[![:space:]]*}"}"
        db="${db%"${db##*[![:space:]]}"}"
        user="${user#"${user%%[![:space:]]*}"}"
        user="${user%"${user##*[![:space:]]}"}"

        if [ -z "$db" ] || [ -z "$user" ]; then
            echo "[POSTGRES_EXTRA_DBS] ERROR: Invalid entry '$entry' (expected 'db:user:password')." >&2
            return 1
        fi

        echo "[POSTGRES_EXTRA_DBS] Ensuring role '$user' and database '$db' exist..."
        PGPASSWORD="$pg_pass" run_as_pg psql -v ON_ERROR_STOP=1 -U "$PG_USER" -d "$PG_DB" \
            -v pg_extra_db="$db" -v pg_extra_user="$user" -v pg_extra_pass="$pass" <<'EOSQL'
SELECT CASE
    WHEN EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'pg_extra_user') THEN
        CASE WHEN :'pg_extra_pass' <> ''
             THEN format('ALTER ROLE %I WITH LOGIN PASSWORD %L', :'pg_extra_user', :'pg_extra_pass')
             ELSE format('ALTER ROLE %I WITH LOGIN', :'pg_extra_user')
        END
    ELSE
        CASE WHEN :'pg_extra_pass' <> ''
             THEN format('CREATE ROLE %I WITH LOGIN PASSWORD %L', :'pg_extra_user', :'pg_extra_pass')
             ELSE format('CREATE ROLE %I WITH LOGIN', :'pg_extra_user')
        END
END \gexec

SELECT format('CREATE DATABASE %I OWNER %I', :'pg_extra_db', :'pg_extra_user')
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'pg_extra_db') \gexec

SELECT format('GRANT ALL PRIVILEGES ON DATABASE %I TO %I', :'pg_extra_db', :'pg_extra_user') \gexec
EOSQL
    done
}

# Ensure pre-exec failures or fencing signals exit immediately
trap 'echo "[FENCE] Received shutdown signal. Exiting..."; exit 1' QUIT TERM INT

INSTANCE_ID="$(hostname)-$(date +%s)-$RANDOM"
LEASE_TTL="${WALG_LOCK_TTL:-30}"

: "${HEARTBEAT_INTERVAL:=$(( LEASE_TTL / 3 ))}"
[ "$HEARTBEAT_INTERVAL" -lt 2 ] && HEARTBEAT_INTERVAL=2

if [ "$HEARTBEAT_INTERVAL" -ge "$LEASE_TTL" ]; then
    HEARTBEAT_INTERVAL=$(( LEASE_TTL / 3 ))
    [ "$HEARTBEAT_INTERVAL" -lt 2 ] && HEARTBEAT_INTERVAL=2
fi

STATE_FILE="$PGDATA/.state_id"
PG_USER="${POSTGRES_USER:-postgres}"
PG_DB="${POSTGRES_DB:-postgres}"

LOCAL_STATE_ID=""
if [ -f "$STATE_FILE" ] && [ -s "$PGDATA/PG_VERSION" ]; then
    LOCAL_STATE_ID=$(cat "$STATE_FILE")
fi

# 1. Acquire S3 Distributed Lock & Check Local State Freshness
echo "[LOCK] Acquiring S3 cluster lock (ID: $INSTANCE_ID, TTL: ${LEASE_TTL}s)..."
ACQUIRE_OUT=$(python3 -u /usr/local/bin/s3_lock.py acquire "$INSTANCE_ID" "$LOCAL_STATE_ID" "$LEASE_TTL" | tee /dev/stderr | grep "^RESULT:")
USE_LOCAL=$(echo "$ACQUIRE_OUT" | cut -d':' -f2 | cut -d'|' -f1)
ACTIVE_STATE_ID=$(echo "$ACQUIRE_OUT" | cut -d'|' -f2)

# 2. Start Heartbeat & Self-Fencing Watchdog immediately after acquiring lock
# Note: In a container PID namespace, SIGKILL (kill -9 1) is ignored by the kernel for PID 1.
# PostgreSQL handles SIGQUIT (immediate shutdown) and SIGTERM/SIGINT.
(
    while true; do
        sleep "$HEARTBEAT_INTERVAL"
        if ! python3 -u /usr/local/bin/s3_lock.py heartbeat "$INSTANCE_ID" "$ACTIVE_STATE_ID"; then
            echo "[FENCE] Lost S3 cluster lock! Fencing Postgres immediately." >&2
            kill -QUIT 1 2>/dev/null || true
            sleep 1
            kill -TERM 1 2>/dev/null || true
            sleep 1
            kill -KILL 1 2>/dev/null || true
            exit 1
        fi
    done
) &

# 3. Wipe stale local disk if another node wrote newer data or local DB is incomplete
if [ "$USE_LOCAL" = "0" ] && [ -n "$(ls -A "$PGDATA")" ]; then
    echo "[WAL-G] Local PGDATA is stale or incomplete. Wiping local directory..."
    find "$PGDATA" -mindepth 1 -delete
fi

# 4. Restore from S3 (using backup-fetch) or initialize fresh DB via docker-ensure-initdb.sh
EXTRA_DBS_SYNCED=0
if [ -z "$(ls -A "$PGDATA")" ]; then
    echo "[WAL-G] PGDATA is empty. Checking S3 for existing backups..."
    BACKUP_LIST=$(run_as_pg wal-g backup-list 2>/dev/null || true)
    if [ "$(printf '%s\n' "$BACKUP_LIST" | sed '/^[[:space:]]*$/d' | wc -l)" -gt 1 ]; then
        echo "[WAL-G] Fetching latest backup from S3..."
        run_as_pg wal-g backup-fetch "$PGDATA" LATEST
        run_as_pg touch "$PGDATA/recovery.signal"
        echo "[WAL-G] Base backup extracted. PostgreSQL will replay archived WALs on boot."
    else
        echo "[WAL-G] No backups found in S3. Initializing fresh database..."
        export POSTGRES_INITDB_ARGS="${POSTGRES_INITDB_ARGS:---data-checksums}"
        docker-ensure-initdb.sh "$@"
        if [ -n "${POSTGRES_EXTRA_DBS:-}" ]; then
            run_as_pg pg_ctl -D "$PGDATA" -o "-c listen_addresses='' -c unix_socket_directories='/var/run/postgresql'" -w start
            ensure_extra_dbs
            run_as_pg pg_ctl -D "$PGDATA" -m fast -w stop
            EXTRA_DBS_SYNCED=1
        fi
    fi
else
    echo "[WAL-G] Local PGDATA matches S3 state ($ACTIVE_STATE_ID). Booting from local disk."
fi

run_as_pg sh -c "printf '%s\n' '$ACTIVE_STATE_ID' > '$STATE_FILE'"

if [ "$(id -u)" = "0" ]; then
    chown postgres:postgres "$STATE_FILE"
fi

# 5. Write optional env-based config & configure PostgreSQL WAL-G settings
if [ -n "${POSTGRES_EXTRA_CONFIG:-}" ]; then
    printf '%s\n' "$POSTGRES_EXTRA_CONFIG" > /etc/postgresql/env_custom.conf
    if [ "$(id -u)" = "0" ]; then
        chown postgres:postgres "/etc/postgresql/env_custom.conf"
    fi
else
    rm -f /etc/postgresql/env_custom.conf
fi

cat <<EOF > "$PGDATA/postgresql.auto.conf"
wal_level = replica
archive_mode = on
archive_command = 'python3 /usr/local/bin/s3_lock.py verify "$INSTANCE_ID" && wal-g wal-push %p'
archive_timeout = ${WALG_ARCHIVE_TIMEOUT:-60}
restore_command = 'wal-g wal-fetch %f %p'

# Load optional user configs (applied after WAL-G settings)
include_if_exists = '/etc/postgresql/env_custom.conf'
include_if_exists = '/etc/postgresql/custom.conf'
EOF
if [ "$(id -u)" = "0" ]; then
    chown postgres:postgres "$PGDATA/postgresql.auto.conf"
fi
# 6. Background Worker: Post-Recovery Extra DBs, Initial Base Backup & Scheduled Retention
(
    until pg_isready -U "$PG_USER" -d "$PG_DB" >/dev/null 2>&1; do
        sleep 2
    done

    PG_PASS=$(get_pg_pass)

    # Wait until recovery (if any) finishes and Postgres is promoted to primary
    until [ "$(PGPASSWORD="$PG_PASS" run_as_pg psql -U "$PG_USER" -d "$PG_DB" -tAc "SELECT pg_is_in_recovery();" 2>/dev/null || true)" = "f" ]; do
        sleep 5
    done

    if [ "$EXTRA_DBS_SYNCED" = "0" ] && [ -n "${POSTGRES_EXTRA_DBS:-}" ]; then
        ensure_extra_dbs || echo "[POSTGRES_EXTRA_DBS] WARNING: Failed to ensure extra databases/users." >&2
    fi

    INIT_BACKUPS=$(run_as_pg wal-g backup-list 2>/dev/null || true)
    if [ "$(printf '%s\n' "$INIT_BACKUPS" | sed '/^[[:space:]]*$/d' | wc -l)" -le 1 ]; then
        echo "[WAL-G] Pushing initial base backup to S3..."
        if python3 -u /usr/local/bin/s3_lock.py verify "$INSTANCE_ID"; then
            run_as_pg wal-g backup-push "$PGDATA" || echo "[WAL-G] WARNING: Initial base backup failed." >&2
        fi
    fi

    BACKUP_INTERVAL=${WALG_BACKUP_INTERVAL:-86400}
    RETENTION_COUNT=${WALG_RETENTION_COUNT:-7}

    while true; do
        sleep "$BACKUP_INTERVAL"
        if python3 -u /usr/local/bin/s3_lock.py verify "$INSTANCE_ID"; then
            echo "[WAL-G] Starting scheduled base backup..."
            if run_as_pg wal-g backup-push "$PGDATA"; then
                run_as_pg wal-g delete retain FULL "$RETENTION_COUNT" --confirm || echo "[WAL-G] WARNING: Backup retention cleanup failed." >&2
            else
                echo "[WAL-G] WARNING: Scheduled base backup failed." >&2
            fi
        else
            echo "[WAL-G] Skipping scheduled backup: lock verification failed." >&2
        fi
    done
) &

echo "[WAL-G] Starting PostgreSQL..."
exec docker-entrypoint.sh "$@"
