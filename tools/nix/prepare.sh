#!/usr/bin/env bash
set -eu
python="$1"
sample="$2"
shift 2
if [ "$#" = 1 ]; then
    set -- "$(cat "$sample")" "$1"
fi
if [ "$#" != 2 ] || [[ "$2" != /* ]]; then
    echo 'usage: bazel run //:prepare -- [IMAGE_TAR] /absolute/path/to/new-bundle' >&2
    exit 2
fi
exec "$python" tools/nix/prepare.py "$@"
