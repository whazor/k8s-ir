#!/usr/bin/env bash
set -eu
exec "$1" -B tools/oci/prepare.py "$2" "$3"
