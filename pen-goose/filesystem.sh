#!/usr/bin/env bash
# AArch64 wtime-aot lacks a directory iterator. Keep the helper and its
# private pipe alive for one launcher invocation, including nested commands.
set -euo pipefail
device=$1
shift
tmp=$(cd "${TMPDIR:-/var/tmp}" && pwd -P)
export PEN_FS_DIR
PEN_FS_DIR=$(mktemp -d "$tmp/pen-fs.XXXXXXXX")
cleanup_files() {
    if [[ -n ${helper:-} ]]; then
        kill "$helper" 2>/dev/null || true
        wait "$helper" 2>/dev/null || true
    fi
    rm -rf -- "$PEN_FS_DIR"
}
trap cleanup_files EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkfifo "$PEN_FS_DIR/requests"
exec {requests}<>"$PEN_FS_DIR/requests"
"$device" <&"$requests" &
helper=$!
"$@"
