set -eu
export LC_ALL=C PGDATA=/data/postgres/db
# Recreate can start a replacement while the preceding server is checkpointing.
while [ -s "$PGDATA/postmaster.pid" ] && read -r old < "$PGDATA/postmaster.pid" && kill -0 "$old" 2>/dev/null; do
  sleep 1
done
if [ ! -d "$PGDATA" ]; then
  # Publish only a fully initialized cluster after an interrupted first boot.
  rm -rf "$PGDATA.init"
  mkdir -m 700 "$PGDATA.init"
  tar -xf /opt/k8s/postgres.tar -C "$PGDATA.init"
  sync
  mv "$PGDATA.init" "$PGDATA"
  sync
fi
exec /opt/k8s/pg/bin/postgres -h 0.0.0.0 -k /tmp -c shared_buffers=8MB -c max_connections=12 -c jit=off
