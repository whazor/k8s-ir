"""One test target, private API server, writable PVC and PostgreSQL Pod."""
from pathlib import Path
import os
import sys
import time

from operation import run

image, limit, case = sys.argv[1:]
sql = Path("/data") / (case + ".sql")
run(image, {"db": "/data"}, f"""
export PGDATA=/data/pg PGHOST=/tmp
pg_ctl -w start -o "-c listen_addresses='' -k /tmp -c dynamic_shared_memory_type=mmap"
query() {{ psql -XqAt -v ON_ERROR_STOP=1 -v cap={int(limit)} -d postgres "$@"; }}
test "$(query -c 'SELECT max_order FROM policy')" = '{int(limit)}'
test "$(query -c 'SELECT count(*) FROM stock WHERE available = 12')" = 8192
result=$(query -f /tmp/inputs/{sql.name})
echo "{case} limit={int(limit)} result=$result"
test "$result" = t
pg_ctl -w stop
""", uid=999, timeout=30, data=[sql])
print(f"case={case} limit={limit} start_ns={os.environ['K8S_IR_START_NS']} end_ns={time.time_ns()}")
