#!/usr/bin/env python3
import os
import sys
import json
import time
import boto3
from botocore.config import Config
from botocore.exceptions import ClientError


def get_s3():
    raw_prefix = os.environ.get("WALG_S3_PREFIX", "").strip()
    if not raw_prefix:
        print("[LOCK] ERROR: WALG_S3_PREFIX environment variable is not set.", file=sys.stderr)
        sys.exit(1)

    prefix = raw_prefix.removeprefix("s3://").strip("/")
    parts = prefix.split("/", 1)
    bucket = parts[0]
    if not bucket:
        print(f"[LOCK] ERROR: Invalid WALG_S3_PREFIX '{raw_prefix}'.", file=sys.stderr)
        sys.exit(1)

    base_path = parts[1].strip("/") if len(parts) > 1 else ""
    lock_key = f"{base_path}/cluster_lock.json" if base_path else "cluster_lock.json"

    force_path = os.environ.get("AWS_S3_FORCE_PATH_STYLE", "false").lower() == "true"
    endpoint = os.environ.get("AWS_ENDPOINT") or None
    region = os.environ.get("AWS_REGION") or "us-east-1"

    s3 = boto3.client(
        "s3",
        endpoint_url=endpoint,
        aws_access_key_id=os.environ.get("AWS_ACCESS_KEY_ID"),
        aws_secret_access_key=os.environ.get("AWS_SECRET_ACCESS_KEY"),
        region_name=region,
        config=Config(
            connect_timeout=5,
            read_timeout=5,
            retries={"max_attempts": 2},
            s3={"addressing_style": "path" if force_path else "auto"},
        ),
    )
    return s3, bucket, lock_key


def read_lock(s3, bucket, key):
    try:
        obj = s3.get_object(Bucket=bucket, Key=key)
        return json.loads(obj["Body"].read().decode("utf-8"))
    except ClientError as e:
        if e.response["Error"]["Code"] in ("NoSuchKey", "404"):
            return None
        raise


def write_lock(s3, bucket, key, data):
    s3.put_object(Bucket=bucket, Key=key, Body=json.dumps(data).encode("utf-8"))


def acquire(instance_id, local_state_id, lease_ttl):
    s3, bucket, key = get_s3()
    while True:
        lock = read_lock(s3, bucket, key)
        now = time.time()

        if lock is None:
            print(f"[LOCK] No existing lock in S3. Acquiring lock for {instance_id}...", flush=True)
            break

        owner = lock.get("owner")
        last_seen = lock.get("timestamp", 0)
        age = now - last_seen

        if owner == instance_id:
            break

        if age < lease_ttl:
            wait_sec = int(lease_ttl - age) + 1
            print(
                f"[LOCK] Active node '{owner}' holds lock (heartbeat {int(age)}s ago). "
                f"Waiting {wait_sec}s for lease expiry...",
                flush=True,
            )
            time.sleep(min(wait_sec, 5))
        else:
            print(f"[LOCK] Previous node '{owner}' expired ({int(age)}s > {lease_ttl}s TTL). Taking over...", flush=True)
            break

    # Determine if local data is valid or stale
    remote_state_id = lock.get("state_id") if lock else None
    use_local = bool(local_state_id and remote_state_id and local_state_id == remote_state_id)
    active_state_id = local_state_id if use_local else instance_id

    write_lock(
        s3,
        bucket,
        key,
        {
            "owner": instance_id,
            "state_id": active_state_id,
            "timestamp": time.time(),
        },
    )

    # Print result for bash entrypoint: USE_LOCAL|NEW_STATE_ID
    print(f"RESULT:{'1' if use_local else '0'}|{active_state_id}", flush=True)


def heartbeat(instance_id, state_id):
    s3, bucket, key = get_s3()
    lock = read_lock(s3, bucket, key)
    if not lock or lock.get("owner") != instance_id:
        print(
            f"[FENCE] CRITICAL: Lock stolen by '{lock.get('owner') if lock else 'NONE'}'! "
            "Self-terminating zombie container.",
            file=sys.stderr,
        )
        sys.exit(1)

    write_lock(
        s3,
        bucket,
        key,
        {
            "owner": instance_id,
            "state_id": state_id,
            "timestamp": time.time(),
        },
    )


def verify(instance_id):
    s3, bucket, key = get_s3()
    lock = read_lock(s3, bucket, key)
    if not lock or lock.get("owner") != instance_id:
        print(
            f"[FENCE] CRITICAL: Operation blocked! Lock owned by '{lock.get('owner') if lock else 'NONE'}'.",
            file=sys.stderr,
        )
        sys.exit(1)


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("Usage: s3_lock.py {acquire|heartbeat|verify} ...", file=sys.stderr)
        sys.exit(1)

    cmd = sys.argv[1]
    if cmd == "acquire" and len(sys.argv) == 5:
        acquire(sys.argv[2], sys.argv[3], int(sys.argv[4]))
    elif cmd == "heartbeat" and len(sys.argv) == 4:
        heartbeat(sys.argv[2], sys.argv[3])
    elif cmd == "verify" and len(sys.argv) == 3:
        verify(sys.argv[2])
    else:
        print(f"Invalid arguments for s3_lock.py: {sys.argv[1:]}", file=sys.stderr)
        sys.exit(1)
