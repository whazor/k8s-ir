#!/usr/bin/env bash
# Keep the server checkpoint and image identical. Force every SQL check to run.
set -euo pipefail
runs=${1:-7}
[[ $runs =~ ^[1-9][0-9]*$ ]] || exit 2
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
common=(--jobs=1 --nocache_test_results --test_output=all --color=no --curses=no)
bazel test "${common[@]}" //tests/state:left >"$tmp/warmup" 2>&1 || { cat "$tmp/warmup"; exit 1; }

printf '%-12s %10s %10s %10s %12s\n' mode mount_ms api_ms pod_sql_ms total_sql_ms
measure() {
    local mode=$1
    shift
    bazel test "${common[@]}" --runs_per_test="$runs" "$@" >"$tmp/$mode" 2>&1 ||
        { cat "$tmp/$mode"; exit 1; }
    printf '%-12s' "$mode"
    for pattern in 'PVC mounts ' 'API ready ' 'pod_to_sql_ms=' 'total_to_sql_ms='; do
        sed -nE "s/.*${pattern}([0-9.]+).*/\\1/p" "$tmp/$mode" | sort -n |
            awk -v n="$runs" '{a[NR]=$1} END {
                if (NR != n) {print "unexpected sample count " NR > "/dev/stderr"; exit 1}
                printf "%11.1f", (a[int((n+1)/2)]+a[int((n+2)/2)])/2
            }'
    done
    printf '\n'
}
measure fresh //tests/state:fresh
measure archive --test_env=K8S_IR_UNPACK=always //tests/state:left
measure warm //tests/state:left
