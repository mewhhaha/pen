#!/usr/bin/env bash
# The AOT runtime exposes files and standard streams, but no spawn primitive.
# For compile, wire one process to Pen's pipes. The Goose host has already
# resolved the grant and sends a NUL-delimited argument vector, never shell text.
set -euo pipefail
dir="$(cd "$(dirname "$0")" && pwd)"
if [[ ${1:-} == desktop ]]; then shift; exec "$dir/play" "$@"; fi
pen=("$dir/pen-bin" --allow-files / --allow-env '*' --)
run_cli() {
  case "${1:-}" in
    compile) ;;
    test-guest|test-squid|run|build|bench|packets|test|diverge|-*)
      project=0
      for arg in "$@"; do
        if [[ $arg == --project || ( $arg == --game && ( $1 == test-guest || $1 == test-squid ) ) ]]; then project=1; fi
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
  if field cwd && [[ -n $cwd ]] && field seconds && field count; then
    [[ $cwd == /* && $seconds =~ ^[0-9]+$ && $count =~ ^[0-9]+$ ]] || exit 1
    argv=()
    for ((i=0;i<count;i++)); do field value; argv+=("$value"); done
    # The plugin can make many builds in one compiler session. Separate
    # timing signals from binary input, including while a pipe is blocked.
    alarm_dir="$(mktemp -d)"
    mkfifo "$alarm_dir/calls"
    exec 6<>"$alarm_dir/calls"
    rm "$alarm_dir/calls"
    rmdir "$alarm_dir"
    # Leave the compiler as the sole writer so an early exit wakes any
    # outstanding read, even when the host still has its write end open.
    exec 5> >(
      exec >&4 4>&- 3<&-
      cd -- "$cwd" || exit 1
      timeout -k 1 0 env -i -- "${argv[@]}" 6>&- <&0 &
      worker=$!
      (
        deadline=(-t "$seconds")
        while read -r "${deadline[@]}" event <&6; do
          case $event in
            begin) deadline=(-t "$seconds") ;;
            idle) deadline=() ;;
            stop) exit 0 ;;
          esac
        done
        echo "plugin: compiler call exceeded ${seconds}s" >&2
        kill -TERM "$worker" 2>/dev/null || true
      ) </dev/null >/dev/null &
      timer=$!
      status=0
      wait "$worker" || status=$?
      echo stop >&6
      wait "$timer"
      printf '%03d' "$status"
    )
    writer=${HOST[1]}
    exec {writer}>&- 4>&-
    while field size; do
      case $size in
        begin|idle) echo "$size" >&6 ;;
        0) break ;;
        *)
          [[ $size =~ ^[1-9][0-9]*$ ]] || break
          head -c "$size" <&3 >&5 || break ;;
      esac
    done
    echo begin >&6
    exec 5>&- 6>&-
  fi
  # After closing the compiler, the host may run a game or package it.
  cat <&3
  exec 3<&- 4>&-
  wait "$pid"
}

# Keep the compiler's stdin/stdout private. Run tests after closing its session
# so guest execution does not count against the compiler process deadline.
run_aot_tests() {
  local backend plan name kind tag flags seconds status passed=0 failed=0
  local compiler=${WTIME_AOT_BIN:-"$dir/test-compiler"}
  if [[ ! -x "$compiler" || ! -x "$dir/test-aot" ]]; then
    echo "build the optional test worker with just pen-goose --guest-aot" >&2
    exit 2
  fi
  compiler="$(readlink -f "$compiler")"
  case "$(uname -m)" in
    x86_64) backend=x64 ;;
    aarch64) backend=aarch64 ;;
    *) echo "unsupported wtime-aot architecture" >&2; exit 2 ;;
  esac
  PEN_TEST_PLAN="$(mktemp -d /var/tmp/pen-tests-XXXXXXXX)"
  export PEN_TEST_PLAN
  trap 'rm -rf -- "$PEN_TEST_PLAN"' EXIT
  # Cumulative output includes every staged module (about 800 MiB for Gdev).
  local pen=("$dir/pen-bin" --output-limit 4294967296 --allow-files / --allow-env '*' --)
  (run_cli "$@")
  cd "$PEN_TEST_PLAN"
  if [[ -f rejections ]]; then read -r passed <rejections; fi
  local index=1
  while [[ -f $index.plan ]]; do
    plan=$index.plan
    ((index+=1))
    "$compiler" "${plan%.plan}.wasm" --backend "$backend" --cdylib -o guest.so
    while IFS= read -r -d '' name; do
      read -r kind tag flags seconds
      status=0
      timeout -k 1 "$seconds" "$dir/test-aot" "$name" "$kind" "$tag" "$flags" </dev/null || status=$?
      if [[ $status == 0 ]]; then
        echo "PASS $name" >&2
        ((passed+=1))
      else
        if [[ $status == 124 ]]; then echo "execution deadline exceeded" >&2; fi
        echo "FAIL $name (exit $status)" >&2
        ((failed+=1))
      fi
    done <"$plan"
    rm -f -- "${plan%.plan}.wasm" guest.so
  done
  echo "guest tests: $passed passed, $failed failed" >&2
  [[ $failed == 0 ]]
}

if [[ ${1:-} == test-guest || ${1:-} == test-squid ]]; then
  for arg in "$@"; do
    if [[ $arg == --aot ]]; then run_aot_tests "$@"; exit $?; fi
  done
fi
run_cli "$@"
