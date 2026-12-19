set -eu
export LC_ALL=C PGDATA=/tmp/data
if [ ! -s "$PGDATA/PG_VERSION" ]; then
  /tmp/pg/bin/initdb -L /tmp/pg/share/postgresql --locale=C --encoding=UTF8 \
    --no-sync --auth=trust --wal-segsize=1
fi
exec /tmp/pg/bin/postgres -h 0.0.0.0 -k /tmp -F -c shared_buffers=8MB -c max_connections=12 -c jit=off
