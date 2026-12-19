set -eu

data=/data/postgres/db
initdb -D "$data" --username=postgres --auth=trust \
    --locale=C --encoding=UTF8 --wal-segsize=1 \
    -c dynamic_shared_memory_type=mmap

# Only the disposable cluster can reach this test database.
echo 'host postgres postgres samenet trust' >> "$data/pg_hba.conf"
