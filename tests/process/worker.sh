set -eu
token=$(cat /proc/sys/kernel/random/uuid)
echo "$token" | sha256sum > /checkpoint/hash
kill -STOP $$
echo "$token" > /checkpoint/token
cat /checkpoint/branch > /checkpoint/result
