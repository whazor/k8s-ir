export PGHOST=/tmp
check() {
    export PGDATA="/$1/pg"
    pg_controldata | grep -Eq '^Database cluster state: +shut down$'
    pg_ctl -w start -o "-c listen_addresses='' -k /tmp -c shared_preload_libraries=vchord.so -c dynamic_shared_memory_type=mmap"
    actual=$(psql -At -v ON_ERROR_STOP=1 -d postgres -c 'SELECT title FROM photos')
    printf '%s contains %s\n' "$1" "$actual"
    test "$actual" = "$2"
    pg_ctl -w stop
}
check left left
check right right
check parent original
