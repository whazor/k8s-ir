# The server keeps this object in SQLite :memory:. Keep the independent
# expected value in the filesystem portion of the checkpoint.
cat /proc/sys/kernel/random/uuid > token
"$KUBECTL" create --validate=false -f - <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: seed
  labels:
    token: "$(cat token)"
YAML
