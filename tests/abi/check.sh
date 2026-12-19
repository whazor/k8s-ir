#!/usr/bin/env bash
set -eu
"$1"
printf 'define i32 @bad() { %%v = call i32 @c_transform(i32 1) ret i32 %%v }\n' > "$TEST_TMPDIR/bad.ll"
if "$2" "$3" "$TEST_TMPDIR/bad.ll" "$TEST_TMPDIR/bad.bc" > "$TEST_TMPDIR/diagnostics" 2>&1; then
    echo "accepted a mismatched call to the Clang-generated interface" >&2
    exit 1
fi
grep -E 'incompatible import|error:' "$TEST_TMPDIR/diagnostics"
if grep -E '^(define|declare) .*@c_' "$4"; then
    echo "optimized server still has C wrapper boundaries" >&2
    exit 1
fi
