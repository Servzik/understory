# The G16 lab's database image: PostgreSQL 18.7 with PgBouncer and Patroni from the PGDG repository, pinned.
# python3-etcd is needed by Patroni's etcd and etcd3 backends: without it only consul and kubernetes load.
FROM postgres:18.7
RUN apt-get update \
 && apt-get install -y --no-install-recommends pgbouncer=1.26.1-1.pgdg13+1 patroni=4.1.5-3.pgdg13+1 python3-etcd=0.4.5-6 \
 && rm -rf /var/lib/apt/lists/*
