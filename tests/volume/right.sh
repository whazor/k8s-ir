export PGDATA=/data/pg PGHOST=/tmp
pg_ctl -w start -o "-c listen_addresses='' -k /tmp -c shared_preload_libraries=vchord.so -c dynamic_shared_memory_type=mmap"
psql -v ON_ERROR_STOP=1 -d postgres -c "UPDATE photos SET title = 'right' WHERE id = 1 AND title = 'original' RETURNING title"
pg_ctl -w stop
