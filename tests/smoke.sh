#!/usr/bin/env bash
# Test the relocated distribution, not binaries in the source tree.
set -euo pipefail
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
tar -xJf "${1:?expected archive}" -C "$root"
bash "$(dirname -- "$0")/portable.sh" "$root"
