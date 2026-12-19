export PGDATA=/data/pg PGHOST=/tmp
pg_ctl -w start -o "-c listen_addresses='' -k /tmp -c dynamic_shared_memory_type=mmap"
test "$(psql -XAt -d postgres -c 'SELECT max_order FROM policy')" = 0
psql -X -v ON_ERROR_STOP=1 -d postgres -c "UPDATE policy SET max_order = $1 WHERE id = 1"
pg_ctl -w stop
