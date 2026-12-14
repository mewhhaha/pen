#!/usr/bin/env bash
# Device adapter for kernels. The AOT executable handles the guest ABI,
# partitions batches and merges replies. Each worker reads its own FIFO
# and can access only this private directory.
set -euo pipefail
binary=$1
shift
for option in "$@"; do
    case "$option" in
        --replay|--spectate|--net|--help|-h)
            # Playback has recorded replies and no live capability.
            export PEN_KERNEL_WORKERS=0
            exec "$@" ;;
    esac
done
count=$((10#$PEN_KERNEL_WORKERS))
if ((count>16)); then count=16; fi
export PEN_KERNEL_WORKERS=$count
PEN_KERNEL_DIR=$(mktemp -d /var/tmp/pen-kernels-XXXXXXXX)
export PEN_KERNEL_DIR
lanes=()
cleanup_pool() {
    local pid
    for pid in "${lanes[@]}"; do kill "$pid" 2>/dev/null || true; done
    for pid in "${lanes[@]}"; do wait "$pid" 2>/dev/null || true; done
    rm -rf -- "$PEN_KERNEL_DIR"
}
trap cleanup_pool EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for ((i=0; i<count; i++)); do
    fifo="$PEN_KERNEL_DIR/wake-$i"
    mkfifo "$fifo"
    # Retain a reader until shutdown, including if a worker fails.
    exec {fd}<>"$fifo"
    (
        cd "$PEN_KERNEL_DIR"
        exec "$binary" --allow-files . -- --kernel-worker "$i"
    ) <&"$fd" >/dev/null &
    lanes+=("$!")
done
# A failed worker must not leave the host waiting for a missing reply.
# Keep the host's stdin even when the caller drives a device via pipes.
"$@" <&0 &
owner=$!
while true; do
    status=0
    wait -n -p done_pid || status=$?
    if [[ ${done_pid:-} == "$owner" ]]; then exit "$status"; fi
    if [[ -z ${done_pid:-} ]]; then exit 1; fi
    : > "$PEN_KERNEL_DIR/failed"
done
