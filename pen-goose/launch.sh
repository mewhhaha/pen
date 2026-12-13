#!/usr/bin/env bash
# The AOT runtime exposes files and standard streams, but no spawn primitive.
# Connect granted compiler processes to Pen. The Goose host has already
# resolved the grant and sends a NUL-delimited argument vector, never shell text.
set -euo pipefail
dir="$(cd "$(dirname "$0")" && pwd)"
if [[ ${1:-} == dev ]]; then shift; exec bash "$dir/dev.sh" "$@"; fi
if [[ ${1:-} == desktop ]]; then shift; exec "$dir/play" "$@"; fi
pen=("$dir/pen-bin" --allow-files / --allow-env '*' --)
run_cli() {
  local gpu=0 aot=0
  case "${1:-}" in
    run|packets|bench|test|diverge|build|-*)
      for arg in "$@"; do
        if [[ $arg == --aot ]]; then aot=1; fi
      done ;;
  esac
  if [[ ${1:-} == run || ${1:-} == check || ${1:-} == -* ]]; then
    for arg in "$@"; do
      if [[ $arg == --gpu ]]; then gpu=1; fi
    done
    if ((gpu)) && [[ ! -x "$dir/pen-gpu" ]]; then
      echo "Build the device with just pen-goose --gpu first" >&2
      exit 1
    fi
  fi
  case "${1:-}" in
    compile|build|export|assets|tool|check|test-guest|test-squid) ;;
    run|bench|packets|test|diverge|-*)
      # A checkout can be inferred from the current directory. Only an
      # explicit bundle can bypass compiler setup without consulting Pen.
      if (( !gpu && !aot )); then
        for arg in "$@"; do
          if [[ $arg == --game ]]; then exec "${pen[@]}" "$@"; fi
        done
      fi ;;
    *) exec "${pen[@]}" "$@" ;;
  esac
  for arg in "$@"; do
    if [[ $1 == tool && $arg == -- ]]; then break; fi
    case "$arg" in --help|-h|-V|--version) exec "${pen[@]}" "$@";; esac
  done
  # Keep each granted process on its own pipes. A plugin can leave its main
  # compiler open while another builds a generator. No shell command strings.
  local work id op ms limit cwd count value i fd size status n worker end
  local -a readers=() writers=() workers=() argv=() roots=() exclude=()
  local output digest recipe_pid=''
  local timed_out=999999999
  work="$(mktemp -d /var/tmp/pen-children-XXXXXXXX)"
  close_input() {
    if [[ -n ${writers[id]:-} ]]; then
      fd=${writers[id]}
      exec {fd}>&-
      unset 'writers[id]'
    fi
  }
  stop_child() {
    close_input
    if [[ -n ${workers[id]:-} && ! -f $work/$id.status ]]; then
      kill -TERM "${workers[id]}" 2>/dev/null || true
      wait "${workers[id]}" 2>/dev/null || true
    fi
    unset 'workers[id]'
    if [[ -n ${readers[id]:-} ]]; then
      fd=${readers[id]}
      exec {fd}<&-
      unset 'readers[id]'
    fi
  }
  cleanup_children() {
    for id in "${!workers[@]}"; do stop_child; done
  }
  cleanup_launch() {
    cleanup_children
    if ((aot)); then aot_stop; fi
    rm -rf -- "$work"
  }
  if ((aot)); then source "$dir/aot.sh"; fi
  trap cleanup_launch EXIT
  if ((aot)); then aot_prepare "$work"; fi
  coproc HOST { PEN_LAUNCH_PIPE=1 PEN_GPU_PIPE="$gpu" exec "${pen[@]}" "$@"; }
  local pid=$HOST_PID
  request_stop() {
    touch "$work/stop"
    if [[ -n $recipe_pid ]]; then kill -TERM -- "-$recipe_pid" 2>/dev/null || true; fi
  }
  if [[ ${1:-} == compile || ${1:-} == assets ]]; then
    for arg in "$@"; do
      if [[ $arg == --watch ]]; then trap request_stop INT TERM; fi
    done
  fi
  exec 3<&"${HOST[0]}" 4>&"${HOST[1]}"
  if ((aot)); then aot_start >&4; fi
  field() { IFS= read -r -d '' "$1" <&3; }
  reply() { printf '%09d' "$1" >&4; }
  send_bytes() {
    n=$(stat -c %s "$work/data")
    reply "$n"
    if ((n)); then cat "$work/data" >&4; fi
  }
  while field op && [[ -n $op ]]; do
    field id && field ms || exit 1
    [[ $id =~ ^[1-9][0-9]*$ && $ms =~ ^[0-9]+$ ]] || exit 1
    printf -v limit '%d.%03d' "$((ms/1000))" "$((ms%1000))"
    case $op in
      cargo)
        # A checkout-owned command, with the original standard streams.
        # It is separate from the compiler plugin's process grants.
        [[ $1 == tool ]] || exit 1
        field cwd && field output && field value && field count || exit 1
        [[ $cwd == /* && $output == "$cwd/"* && $count =~ ^[0-9]+$ ]] || exit 1
        argv=()
        for ((i=0;i<count;i++)); do field arg; argv+=("$arg"); done
        status=0
        (cd -- "$cwd" && PEN_EXECUTABLE="$dir/pen" PEN_PROJECT="$cwd" \
          exec cargo run --quiet --locked --manifest-path "$output" --bin "$value" -- "${argv[@]}") 3<&- 4>&- || status=$?
        reply "$status" ;;
      metadata)
        field count && [[ $count =~ ^[0-9]+$ ]] || exit 1
        roots=()
        for ((i=0;i<count;i++)); do
          field value && [[ $value == /* ]] || exit 1
          if [[ -d $value ]]; then roots+=("$value"); fi
        done
        if [[ -e $work/stop ]]; then reply "$timed_out"; continue; fi
        : >"$work/data"
        if ((${#roots[@]})); then
          LC_ALL=C find "${roots[@]}" \( -name .pen -o -name .git \) -prune -o \
            -type f -printf '%s %T@ %C@ %i %p\0' >"$work/data" 2>/dev/null || true
        fi
        send_bytes ;;
      touch)
        field value || exit 1
        if [[ $value == */records/steps/*.json && -f $value && ! -L $value ]] && touch -c -- "$value"; then
          reply 0
        else
          reply 1
        fi ;;
      installed)
        field value || exit 1
        if type -P -- "$value" >/dev/null; then reply 0; else reply 1; fi ;;
      show|recipe)
        field cwd && field value || exit 1
        [[ $cwd == /* && $value != -* ]] || exit 1
        if [[ $op == show ]]; then
          if (cd -- "$cwd" && exec just --show "$value") </dev/null 3<&- 4>&- >"$work/data"; then
            send_bytes
          else
            reply "$timed_out"
          fi
        else
          status=0
          (cd -- "$cwd" && exec setsid just "$value") </dev/null 3<&- 4>&- &
          recipe_pid=$!
          wait "$recipe_pid" || status=$?
          if [[ -e $work/stop ]]; then
            kill -TERM -- "-$recipe_pid" 2>/dev/null || true
            wait "$recipe_pid" 2>/dev/null || true
          fi
          recipe_pid=''
          reply "$status"
        fi ;;
      executable)
        # Goose writes files itself. The bundled host has no chmod import.
        field output || exit 1
        if [[ $output == /*/.pen-build-*/?* && -f $output && ! -L $output ]] && chmod 755 -- "$output"; then
          reply 0
        else
          reply 1
        fi ;;
      snapshot)
        field output && field count || exit 1
        [[ $count =~ ^[0-9]+$ ]] || exit 1
        roots=()
        for ((i=0;i<count;i++)); do
          field value
          [[ $value == /* ]] || exit 1
          if [[ -e $value ]]; then roots+=("$value"); fi
        done
        if [[ -e $work/stop ]]; then
          printf '!%063d' 0 >&4
          continue
        fi
        exclude=()
        if [[ -e $output ]]; then exclude=('!' -samefile "$output"); fi
        # Directory times include changes to the compiler's own output.
        # Compare entries and file metadata, ignoring generated directories.
        digest=$(
          if ((${#roots[@]})); then
            LC_ALL=C find "${roots[@]}" \
              \( -name .pen -o -name .git \) -prune -o \
              -type f "${exclude[@]}" -printf '%p\0%i %s %T@ %C@\0' 2>/dev/null || true
          fi | sha256sum
        )
        printf '%s' "${digest:0:64}" >&4 ;;
      spawn)
        field cwd && field count || exit 1
        [[ $cwd == /* && $count =~ ^[0-9]+$ ]] || exit 1
        argv=()
        for ((i=0;i<count;i++)); do field value; argv+=("$value"); done
        mkfifo "$work/in" "$work/out"
        (
          exec 3<&- 4>&-
          for fd in "${writers[@]}" "${readers[@]}"; do exec {fd}>&-; done
          cd -- "$cwd" || exit 1
          exec timeout -k 1 0 env -i -- "${argv[@]}" 2> >(tee "$work/$id.err" >&2)
        ) <"$work/in" >"$work/out" &
        workers[id]=$!
        exec {fd}>"$work/in"
        writers[id]=$fd
        exec {fd}<"$work/out"
        readers[id]=$fd
        rm "$work/in" "$work/out" ;;
      write)
        field size
        [[ $size =~ ^[0-9]+$ ]] || exit 1
        # Drain the frame before writing, even if the child has exited.
        head -c "$size" <&3 >"$work/data"
        if [[ -n ${writers[id]:-} ]] && timeout "$limit" cat "$work/data" >&"${writers[id]}"; then reply 0
        else reply 1; fi ;;
      read)
        field size
        [[ $size =~ ^[0-9]+$ ]] || exit 1
        status=0
        # WIT reads return up to max bytes. Waiting for the entire size
        # would deadlock a child waiting for its next input after a short reply.
        if ((size)); then
          timeout "$limit" dd bs="$size" count=1 status=none <&"${readers[id]}" >"$work/data" || status=$?
        else
          : >"$work/data"
        fi
        if [[ $status == 124 && ! -s $work/data ]]; then reply "$timed_out"
        else send_bytes; fi ;;
      close) close_input ;;
      kill) [[ -f $work/$id.status ]] || kill -TERM "${workers[id]}" 2>/dev/null || true ;;
      drop) stop_child ;;
      wait)
        worker=${workers[id]}
        if [[ ! -f $work/$id.status ]]; then
          end=$(( $(date +%s%3N) + ms ))
          while kill -0 "$worker" 2>/dev/null; do
            if (( $(date +%s%3N) >= end )); then reply "$timed_out"; continue 2; fi
            sleep 0.01
          done
          status=0
          wait "$worker" || status=$?
          echo "$status" >"$work/$id.status"
        fi
        reply "$(<"$work/$id.status")" ;;
      tail)
        tail -c 65536 "$work/$id.err" >"$work/data"
        send_bytes ;;
      *) exit 1 ;;
    esac
  done
  cleanup_children
  trap - INT TERM
  # After closing the compiler, the host may run a game or package it.
  if ((gpu)); then "$dir/pen-gpu" <&3 >&4; fi
  cat <&3
  exec 3<&- 4>&-
  local launch_status=0
  wait "$pid" || launch_status=$?
  cleanup_launch
  trap - EXIT
  return "$launch_status"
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
