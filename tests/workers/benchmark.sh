#!/usr/bin/env bash
# Run from the repository root. Cap both recipe and test parallelism.
set -euo pipefail
case "${1:-full}" in
    sample) targets=(//tests/workers:sample); expected=8 ;;
    full) targets=(//tests/workers:cow //tests/workers:overlay); expected=64 ;;
    *) echo "usage: $0 [sample|full]" >&2; exit 2 ;;
esac
common=(--jobs=2 --local_test_jobs=2 --strategy=K8sFixture=worker
        --worker_max_instances=K8sFixture=2 --test_env=K8S_IR_VOLUME_STATS=1
        --color=no --curses=no)
bazel test "${common[@]}" --nocache_test_results --test_output=all "${targets[@]}" 2>&1 |
    gawk -v expected="$expected" '
        function median(a, n) {
            n = asort(a)
            return (a[int((n+1)/2)] + a[int((n+2)/2)]) / 2
        }
        /K8sFixture worker=|Elapsed time:|^Executed / { print }
        /Test output for \/\/tests\/workers:/ {
            mode = $0 ~ /:cow_/ ? "cow" : "overlay"
        }
        /^PVC mounts / { mounts[mode][++count[mode]] = $3 }
        /^case=/ {
            split($3, start, "=")
            split($4, finish, "=")
            elapsed[mode][count[mode]] = (finish[2] - start[2]) / 1000000
            events[start[2]]++
            events[finish[2]]--
        }
        match($0, /upper=[0-9]+ bytes \(([0-9]+) allocated/, size) {
            allocation[mode][count[mode]] = size[1] + 0
            total[mode] += size[1]
        }
        /^(FAIL|ERROR):/ { failed = 1 }
        failed { print > "/dev/stderr" }
        END {
            if (failed) exit 1
            print "backend   tests  mount_ms  case_ms  upper_KiB  sum_MiB"
            for (m in count) {
                if (count[m] != expected || length(allocation[m]) != expected || length(elapsed[m]) != expected) exit 1
                printf "%-9s %5d %9.1f %8.1f %10.1f %8.1f\n", m, count[m], median(mounts[m]), median(elapsed[m]), median(allocation[m])/1024, total[m]/1048576
            }
            if (length(count) != 2) exit 1
            n = asorti(events, stamps, "@ind_str_asc")
            for (i = 1; i <= n; i++) {
                active += events[stamps[i]]
                if (active > peak) peak = active
            }
            print "Peak concurrent cases:", peak
        }'
echo "Repeating with cached test results"
bazel test "${common[@]}" --test_summary=terse "${targets[@]}"
