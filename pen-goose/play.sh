#!/usr/bin/env bash
# Connect the AOT player's inherited streams to the Goose SDL2 device.
set -euo pipefail
dir="$(cd "$(dirname "$0")" && pwd)"
if [[ ! -x "$dir/pen-window" ]]; then
    echo "Build the device with just pen-goose --desktop first" >&2
    exit 1
fi
if [[ -x "$dir/player-bin" ]]; then
    player=("$dir/player-bin" --allow-files / --allow-env '*' -- --window)
    if [[ $# -gt 0 && $1 != -* ]]; then player+=(--game "$1"); shift; fi
else
    cd "$dir"
    player=(./pen --allow-files . -- --window --data data)
fi
for arg in "$@"; do
    if [[ $arg == --help ]]; then exec "${player[@]}" --help; fi
done
device="$dir/pen-window"
for arg in "$@"; do
  if [[ $arg == --gpu ]]; then
    device="$dir/pen-window-gpu"
    if [[ ! -x "$device" ]]; then
      echo "This player needs a --desktop --gpu build for WebGPU" >&2
      exit 1
    fi
  fi
done
coproc DEVICE { exec "$device"; }
pid=$DEVICE_PID
exec 3<&"${DEVICE[0]}" 4>&"${DEVICE[1]}"
status=0
"${player[@]}" "$@" <&3 >&4 || status=$?
writer=${DEVICE[1]:-}
if [[ -n $writer ]]; then exec {writer}>&-; fi
exec 3<&- 4>&-
wait "$pid" || status=1
exit "$status"
