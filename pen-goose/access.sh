#!/usr/bin/env bash
# Keep the accessibility connection outside the Wasm host. Each run has
# a private mailbox and an independent name on the accessibility bus.
launch_access_device() {
    local window=$1
    shift
    if [[ -n ${PEN_ACCESS_DIR:-} || ${PEN_A11Y:-1} == 0 || ${PEN_A11Y_ATSPI:-1} == 0 ]]; then return; fi
    if [[ -z ${PEN_A11Y_ATSPI:-} ]]; then
        if ((!window)) || [[ -z ${DBUS_SESSION_BUS_ADDRESS:-} || ! -x "$dir/pen-access" ]]; then return; fi
    elif [[ ! -x "$dir/pen-access" ]]; then
        echo "pen: PEN_A11Y_ATSPI needs the --desktop build" >&2
        return
    fi
    exec bash "$dir/access.sh" "$dir/pen-access" "$0" "$@"
}

if [[ ${BASH_SOURCE[0]} != "$0" ]]; then return; fi
set -euo pipefail
device=$1
shift
PEN_ACCESS_DIR=$(mktemp -d /var/tmp/pen-access-XXXXXXXX)
export PEN_ACCESS_DIR
# The listener removes this marker when the desktop requests a tree.
if [[ -z ${PEN_A11Y_ATSPI:-} ]]; then : > "$PEN_ACCESS_DIR/standby"; fi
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
