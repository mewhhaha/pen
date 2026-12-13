#!/usr/bin/env bash
# The AOT runtime exposes files and standard streams, but no spawn primitive.
# For compile, wire one process to Pen's pipes. The Goose host has already
# resolved the grant and sends a NUL-delimited argument vector, never shell text.
set -euo pipefail
dir="$(cd "$(dirname "$0")" && pwd)"
if [[ ${1:-} == desktop ]]; then shift; exec "$dir/play" "$@"; fi
pen=("$dir/pen-bin" --allow-files / --allow-env '*' --)
case "${1:-}" in
  compile) ;;
  test-guest|test-squid)
    project=0
    for arg in "$@"; do
      if [[ $arg == --project || $arg == --game ]]; then project=1; fi
    done
    if [[ $project == 0 ]]; then exec "${pen[@]}" "$@"; fi ;;
  *) exec "${pen[@]}" "$@" ;;
esac
for arg in "$@"; do
  case "$arg" in --help|-h|-V|--version) exec "${pen[@]}" "$@";; esac
done
coproc HOST { PEN_LAUNCH_PIPE=1 exec "${pen[@]}" "$@"; }
pid=$HOST_PID
exec 3<&"${HOST[0]}" 4>&"${HOST[1]}"
field() { IFS= read -r -d '' "$1" <&3; }
if field cwd && field seconds && field count; then
  [[ $cwd == /* && $seconds =~ ^[0-9]+$ && $count =~ ^[0-9]+$ ]] || exit 1
  argv=()
  for ((i=0;i<count;i++)); do field value; argv+=("$value"); done
  # Leave the compiler as the sole writer so an early exit wakes any
  # outstanding read, even when the host still has its write end open.
  exec 5> >(
    exec >&4 4>&- 3<&-
    cd -- "$cwd" || exit 1
    status=0
    timeout -k 1 "$seconds" env -i -- "${argv[@]}" || status=$?
    printf '%03d' "$status"
  )
  writer=${HOST[1]}
  exec {writer}>&- 4>&-
  while field size && [[ $size =~ ^[1-9][0-9]*$ ]]; do
    head -c "$size" <&3 >&5 || break
  done
  exec 5>&-
fi
exec 3<&- 4>&-
wait "$pid"
