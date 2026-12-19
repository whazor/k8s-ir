"""Check isolated writes and time the first verified SQL read in a restored branch."""
import os
from pathlib import Path
import re
import sys
import time

from client import Client
from operation import run

branch, image = sys.argv[1:]
assert branch in ("left", "right", "fresh")
api = Client()
path = "/api/v1/namespaces/default/configmaps/fixture"
seed = api(path)
assert seed["metadata"]["uid"] == Path("uid").read_text()
assert seed["data"]["value"] == "original"
api(path, "PATCH", {"data": {"value": branch}})
start = time.time_ns()
log = run(image, {"db": "/data"}, f"""
export PGDATA=/data/pg PGHOST=/tmp
if test {branch} = fresh; then
    initdb --wal-segsize=1 -D "$PGDATA" --username=postgres --auth-local=trust \
        --auth-host=scram-sha-256 --locale=C --encoding=UTF8
fi
pg_controldata | grep -Eq '^Database cluster state: +shut down$'
pg_ctl -W start -o "-c listen_addresses='' -k /tmp -c dynamic_shared_memory_type=mmap"
until pg_isready -q -d postgres; do sleep 0.01; done
if test {branch} = fresh; then
    psql -v ON_ERROR_STOP=1 -d postgres -f /tmp/inputs/schema.sql
fi
test "$(psql -At -d postgres -c 'SELECT title FROM items')" = original
echo "verified_ns=$(date +%s%N)"
psql -v ON_ERROR_STOP=1 -d postgres -c "UPDATE items SET title = '{branch}'"
test "$(psql -At -d postgres -c 'SELECT title FROM items')" = {branch}
pg_ctl -w stop
""", uid=999, timeout=30, data=["/data/schema.sql"] if branch == "fresh" else [])
assert api(path)["data"]["value"] == branch
verified = int(re.search(r"verified_ns=(\d+)", log)[1])
elapsed = (verified - int(os.environ["K8S_IR_START_NS"])) / 1e6
print(f"{branch} seed={seed['metadata']['uid']} pod_to_sql_ms={(verified-start)/1e6:.1f} total_to_sql_ms={elapsed:.1f}")
