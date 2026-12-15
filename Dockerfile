ARG PG_VERSION=16
FROM postgres:${PG_VERSION}-bookworm

ARG WALG_VERSION=v3.0.10

RUN apt-get update && apt-get install -y --no-install-recommends \
    curl ca-certificates python3 python3-boto3 \
    && curl -fL "https://github.com/wal-g/wal-g/releases/download/${WALG_VERSION}/wal-g-pg-20.04-amd64.tar.gz" -o /tmp/walg.tar.gz \
    && tar -xzf /tmp/walg.tar.gz -C /usr/local/bin/ \
    && mv /usr/local/bin/wal-g-pg-20.04-amd64 /usr/local/bin/wal-g \
    && chmod +x /usr/local/bin/wal-g \
    && rm -rf /tmp/walg.tar.gz /var/lib/apt/lists/*

COPY s3_lock.py /usr/local/bin/s3_lock.py
COPY walg-entrypoint.sh /usr/local/bin/walg-entrypoint.sh
RUN chmod +x /usr/local/bin/s3_lock.py /usr/local/bin/walg-entrypoint.sh

ENTRYPOINT ["walg-entrypoint.sh"]
CMD ["postgres"]
