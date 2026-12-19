export PGDATA=/data/pg PGHOST=/tmp
pg_ctl -w start -o "-c listen_addresses='' -k /tmp -c dynamic_shared_memory_type=mmap"
psql -v ON_ERROR_STOP=1 -d postgres -f /tmp/inputs/schema.sql
pg_ctl -w stop
