export PGDATA=/data/pg PGHOST=/tmp
pg_ctl -w start -o "-c listen_addresses='' -k /tmp -c shared_preload_libraries=vchord.so -c dynamic_shared_memory_type=mmap"
psql -v ON_ERROR_STOP=1 -d postgres <<'SQL'
CREATE EXTENSION vchord CASCADE;
CREATE TABLE photos (id int PRIMARY KEY, title text NOT NULL);
INSERT INTO photos VALUES (1, 'original');
SQL
pg_ctl -w stop
