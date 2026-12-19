#!/usr/bin/env bash
set -eu
exec "$1" -B "${@:2}"
