#!/usr/bin/env bash
# Keep the accessibility connection outside the Wasm host. Each run has
# a private mailbox and an independent name on the accessibility bus.
set -euo pipefail
device=$1
shift
PEN_ACCESS_DIR=$(mktemp -d /var/tmp/pen-access-XXXXXXXX)
export PEN_ACCESS_DIR
(cd "$PEN_ACCESS_DIR" && exec "$device" </dev/null >&2) &
listener=$!
cleanup_access() {
    kill "$listener" 2>/dev/null || true
    wait "$listener" 2>/dev/null || true
    rm -rf -- "$PEN_ACCESS_DIR"
}
trap cleanup_access EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
"$@"
