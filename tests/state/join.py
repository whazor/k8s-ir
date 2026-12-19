"""A second API checkpoint inherits the first volume and adds an independent one."""
import json
import sys
from operation import request, run

assert json.loads(request("configmaps/fixture"))["data"]["value"] == "joined"
run(sys.argv[1], {"db": "/data", "files": "/files"}, """
export PGDATA=/data/pg PGHOST=/tmp
pg_ctl -w start -o "-c listen_addresses='' -k /tmp -c dynamic_shared_memory_type=mmap"
test "$(cat /files/title)" = original
test "$(psql -At -d postgres -c 'SELECT title FROM items')" = "$(cat /files/title)"
pg_ctl -w stop
""", uid=999, timeout=30)
