#!/usr/bin/env bash
# The AOT runtime exposes files and standard streams, but no spawn primitive.
# Connect granted compiler processes to Pen. The Goose host has already
# resolved the grant and sends a NUL-delimited argument vector, never shell text.
set -euo pipefail
dir="$(cd "$(dirname "$0")" && pwd)"
export PEN_REPORT_SYSTEM="linux $HOSTTYPE"
if [[ -r /proc/sys/kernel/osrelease ]]; then PEN_REPORT_SYSTEM+=", $(</proc/sys/kernel/osrelease)"; fi
if [[ ${1:-} == web || ${1:-} == dev ]]; then
    "$dir/pen-bin" -- --check-arguments "$@"
fi
if [[ ${1:-} == web ]]; then shift; exec bash "$dir/dev.sh" --web "$@"; fi
if [[ ${1:-} == dev ]]; then shift; exec bash "$dir/dev.sh" "$@"; fi
if [[ ${1:-} == desktop ]]; then shift; exec "$dir/play" "$@"; fi
# Only interactive play opts into a window implicitly. Scripts and
# redirected commands can select either mode explicitly.
window=0
case "${1:-}" in
  run|-*)
    display_mode=auto
    for option in "$@"; do
        case "$option" in --window) window=1; display_mode=explicit ;; --headless) display_mode=explicit ;; esac
    done
    if [[ $display_mode == auto && $1 == run && -t 0 && -t 1 && -x $dir/pen-window &&
          -n ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]]; then
        set -- "$@" --window
        window=1
    fi
    if ((window)) && [[ -z ${PEN_KERNEL_WORKERS:-} && -f $dir/kernel.sh &&
          ${PEN_KERNELS:-} != 0 && ${PEN_KERNELS:-} != false ]] &&
       ((BASH_VERSINFO[0]>5 || (BASH_VERSINFO[0]==5 && BASH_VERSINFO[1]>=1))); then
        export PEN_KERNEL_WORKERS=auto
    fi
    if [[ -z ${PEN_ACCESS_DIR:-} && -n ${PEN_A11Y_ATSPI:-} && $PEN_A11Y_ATSPI != 0 ]]; then
        if [[ -x "$dir/pen-access" ]]; then
            exec bash "$dir/access.sh" "$dir/pen-access" "$0" "$@"
        fi
        echo "pen: PEN_A11Y_ATSPI needs the --desktop build" >&2
    fi
    if [[ -z ${PEN_MOVIE_WORK:-} ]]; then
        for ((pos=1; pos<$#; pos++)); do
            if [[ ${!pos} == --record ]]; then
                next=$((pos+1))
                exec bash "$dir/movie.sh" "${!next}" "$0" "$@"
            fi
        done
    fi
    ;;
esac
if [[ -z ${PEN_KERNEL_DIR:-} && ${PEN_KERNEL_WORKERS:-} =~ ^(auto|[1-9][0-9]{0,8})$ &&
      (${1:-} == run || ${1:-} == --game) ]]; then
  exec bash "$dir/kernel.sh" "$dir/pen-bin" "$0" "$@"
fi
pen=("$dir/pen-bin" --allow-files / --allow-env '*' --)
run_cli() {
  unset PEN_GUEST_OFFER PEN_GUEST_AOT
  local mods=0 net=0 link=0 gpu=0 http=0 audio=0 aot=0 offer=0 software=${PEN_SOFTWARE:-0}
  local hdr=${PEN_HDR:-0}
  for arg in "$@"; do
    case "$arg" in --record|--shot|--screenshot|--script|--script-file) hdr=0 ;; esac
  done
  case "${1:-}" in
    run|packets|bench|test|-*)
      for arg in "$@"; do if [[ $arg == --mod ]]; then mods=$((mods+1)); fi; done ;;
  esac
  # wtime charges all writes in a process, including the second copy
  # of each object when a package is also published to a local store.
  case "${1:-}" in
    build|export|patch|apply|remote|push|serve|check)
      pen=("$dir/pen-bin" --output-limit 1099511627776 --allow-files / --allow-env '*' --) ;;
  esac
  case "${1:-}" in
    --web-host|relay) http=1 ;;
    remote|push|serve) link=1 ;;
    bake-lightmaps)
      if [[ ${2:-} == --help || ${2:-} == -h ]]; then exec "${pen[@]}" "$@"; fi
      gpu=1 ;;
    loudness) if [[ -x "$dir/pen-audio" ]]; then audio=1; fi ;;
    test-guest|test-squid)
      local scenario=0
      for arg in "$@"; do
        case "$arg" in --session) scenario=1 ;; --software) software=1 ;; --aot) aot=1 ;; esac
      done
      if ((scenario)); then
        if [[ -x "$dir/pen-gpu" ]]; then gpu=1; fi
      else aot=0; fi ;;
    test)
      if [[ -x "$dir/pen-gpu" ]]; then gpu=1; fi
      for arg in "$@"; do
        case "$arg" in --software) software=1 ;; --aot) aot=1 ;; --last) gpu=0 ;; --review) http=1 ;; esac
      done ;;
    run|packets|bench|diverge|fuzz|build|-*)
      for arg in "$@"; do
        if [[ $arg == --aot || ( $1 == build && $arg == --cpu ) ]]; then aot=1; fi
        if [[ $arg == --net ]]; then net=1; fi
        if [[ $arg == --devtools-listen || $arg == --spectate || $arg == --broadcast ]]; then link=1; fi
      done ;;
  esac
  if [[ -f $dir/aot.sh ]]; then
    source "$dir/aot.sh"
    if ((!aot)) && aot_preferred "$@"; then
      case "$1" in
        run|-*) offer=1 ;;
        *) aot=1 ;;
      esac
    fi
  elif ((aot)); then
    echo "Build the guest worker with just pen-goose --guest-aot first" >&2
    return 1
  fi
  # CPU asset checks can reuse the native decoders without a graphics
  # adapter. A CLI-only rebuild may leave an older device in this directory.
  if [[ ${1:-} == check && -x "$dir/pen-gpu" && -r "$dir/libwgpu_native.so" &&
        -r "$dir/libpen-gpu-callbacks.so" ]] &&
     cmp -s <(tail -c 64 "$dir/pen-bin") <(tail -c 64 "$dir/pen-gpu"); then
    gpu=1
  fi
  if [[ ${1:-} == bake-lightmaps || ${1:-} == run || ${1:-} == check || ${1:-} == -* ]]; then
    for arg in "$@"; do
      if [[ $arg == --gpu && $1 != --web-host ]]; then
        if [[ $1 == check ]] && ((!gpu)); then
          echo "Rebuild the CLI and its shader checker with just pen-goose --gpu" >&2
          return 1
        fi
        gpu=1
      fi
      if [[ $arg == --software && ( $1 == run || $1 == -* ) ]]; then gpu=1; software=1; fi
    done
    if ((gpu)) && [[ ! -x "$dir/pen-gpu" ]]; then
      echo "Build the device with just pen-goose --gpu first" >&2
      exit 1
    fi
  fi
  if [[ -n ${PEN_MOVIE_WORK:-} && -x "$dir/pen-audio" ]] && ((!gpu)); then audio=1; fi
  case "${1:-}" in
    remote|serve|push|relay|codegen|compile|build|export|assets|loudness|bake-lightmaps|clean|apply|tool|check|test|test-guest|test-squid) ;;
    run|bench|packets|diverge|fuzz|-*)
      # A checkout can be inferred from the current directory. Only an
      # explicit bundle can bypass compiler setup without consulting Pen.
      if (( !window && !gpu && !aot && !offer && !link && !net && !audio && mods<2 )); then
        for arg in "$@"; do
          if [[ $arg == --game ]]; then exec "${pen[@]}" "$@"; fi
        done
      fi ;;
    *) exec "${pen[@]}" "$@" ;;
  esac
  for arg in "$@"; do
    if [[ $1 == tool && $arg == -- ]]; then break; fi
    case "$arg" in --help|-h|-V|--version|--licenses) exec "${pen[@]}" "$@";; esac
  done
  local screen="$dir/pen-window" show=0
  if ((window)); then
    if ((gpu)); then screen="$dir/pen-window-gpu"; fi
    if [[ ! -x $screen ]]; then
      echo "Build the device with just pen-goose --desktop (and --gpu for WebGPU) first" >&2
      exit 1
    fi
    audio=0
  fi
  if ((http || window)); then
    if ((http)) && [[ ! -x "$dir/pen-socket" ]]; then
      echo "Build the socket device with just pen-goose --http first" >&2
      exit 1
    fi
    pen=("$dir/pen-bin" --output-limit 1099511627776 --allow-files / --allow-env '*' --)
  fi
  # Keep each granted process on its own pipes. A plugin can leave its main
  # compiler open while another builds a generator. No shell command strings.
  local work id op ms limit cwd count value i fd size status n worker end env_count supervisor
  local -a readers=() writers=() workers=() argv=() roots=() exclude=()
  local -a playing=()
  local output digest recipe_pid=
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
  # Player groups are keyed by our own child PIDs. Received package names
  # are only ever compared as data and cannot name an executable.
  stop_players() {
    local child active live job
    live=$(jobs -pr)
    for child in "${!playing[@]}"; do
      active=0
      while read -r job; do
        if [[ $job == "$child" ]]; then active=1; break; fi
      done <<<"$live"
      if ((active)); then
        if [[ -n ${1:-} && ${playing[child]} != "$1" ]]; then continue; fi
        kill -TERM -- "-$child" 2>/dev/null || kill -TERM "$child" 2>/dev/null || true
      fi
      wait "$child" 2>/dev/null || true
      unset 'playing[child]'
    done
  }
  cleanup_children() {
    if ((${#playing[@]})); then stop_players; fi
    for id in "${!workers[@]}"; do stop_child; done
  }
  cleanup_launch() {
    local work=$1 aot=$2 link=$3 net=$4
    cleanup_children
    # A worker started after module inspection inherits any open mod pipes.
    if ((aot)); then aot_stop; fi
    if declare -F mods_stop >/dev/null; then mods_stop; fi
    if ((link || net)); then link_stop; fi
    rm -rf -- "$work"
  }
  # An errexit can unwind the local scope before EXIT runs.
  local cleanup_command
  printf -v cleanup_command 'cleanup_launch %q %q %q %q' "$work" "$((aot || offer))" "$link" "$net"
  trap "$cleanup_command" EXIT
  if ((link || net)); then source "$dir/link.sh"; link_prepare "$work"; fi
  if ((offer)); then export PEN_GUEST_OFFER="$work/aot"; fi
  if ((aot)); then aot_prepare "$work"; fi
  if ((mods>1)); then source "$dir/mods.sh"; mods_prepare "$work" "$mods"; fi
  local butler_ready=0
  if [[ -n ${BUTLER_API_KEY:-} ]]; then butler_ready=1; fi
  coproc HOST { PEN_BUTLER_READY="$butler_ready" PEN_SHIP_WORK="$work" PEN_VISUAL_WORK="$work/visual" PEN_LAUNCH_PIPE=1 PEN_WINDOW_PIPE="$window" PEN_GPU_PIPE="$gpu" PEN_AUDIO_PIPE="$audio" exec "${pen[@]}" "$@"; }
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
  if ((link || net)); then link_start >&4; fi
  if ((mods>1)); then mods_start >&4; fi
  if [[ $1 == serve || $1 == push || $1 == remote ]]; then
    trap 'kill "$link_pid" "$pid" 2>/dev/null || true' INT TERM
  fi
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
      guest)
        ((offer && !aot)) || exit 1
        aot_prepare "$work"
        aot_start >&4
        aot=1
        reply 0 ;;
      window)
        ((window)) || exit 1
        show=1 ;;
      steamcmd|butler)
        [[ $1 == build ]] || exit 1
        if [[ $op == steamcmd ]]; then
          [[ $id == 5 && -n ${STEAM_BUILD_USER:-} ]] || exit 1
          tool=${PEN_STEAMCMD:-steamcmd}
        else
          [[ ( $id == 4 || $id == 6 ) && $butler_ready == 1 ]] || exit 1
          tool=${PEN_BUTLER:-butler}
        fi
        argv=()
        for ((i=0;i<id;i++)); do field arg; argv+=("$arg"); done
        status=0
        "$tool" "${argv[@]}" </dev/null 3<&- 4>&- >&2 || status=$?
        reply "$status" ;;
      wasm-version)
        [[ $1 == build ]] || exit 1
        if ! command -v wasm-opt >/dev/null; then reply 0
        elif wasm-opt --version >"$work/data" 3<&- 4>&-; then send_bytes
        else reply "$timed_out"; fi ;;
      wasm-opt)
        [[ $1 == build ]] || exit 1
        maps=()
        if [[ $id == 2 ]]; then
          maps=(--input-source-map "$work/input.map" --output-source-map "$work/output.map"
                --output-source-map-url pen-optimized.map)
        fi
        status=0
        wasm-opt -O3 --all-features --debuginfo "$work/input.wasm" -o "$work/output.wasm" \
          "${maps[@]}" 3<&- 4>&- >&2 || status=$?
        reply "$status" ;;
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
      player-stop|player-loose|player-bundle)
        [[ $1 == serve ]] && field value && [[ $value == /* ]] || exit 1
        if [[ $op == player-stop ]]; then
          if ((${#playing[@]})); then stop_players "$value"; fi
        else
          if [[ ! -x "$dir/player-bin" || ! -x "$dir/play" ]] || ! command -v setsid >/dev/null; then
            reply 1; continue
          fi
          PEN_KERNEL_WORKERS=0 PEN_A11Y_ATSPI=0 PEN_STEAM=0 PEN_REPORTS=off \
            setsid "$dir/play" "--$op" "$value" </dev/null >&2 3<&- 4>&- &
          playing[$!]="$value"
        fi
        reply 0 ;;
      package-list)
        [[ $1 == push ]] || exit 1
        field value && [[ $value == /* ]] || exit 1
        if LC_ALL=C find "$value" -type f -printf '%P\0%s\0%m\0' >"$work/data"; then send_bytes
        else reply "$timed_out"; fi ;;
      package-block)
        [[ $1 == push || $1 == serve || $1 == build ]] || exit 1
        field value && field n && [[ $value == /* && $n =~ ^[0-9]+$ ]] || exit 1
        if [[ -f $value && ! -L $value ]] &&
           dd if="$value" of="$work/data" bs=1048576 skip="$n" count=1 status=none; then send_bytes
        else reply "$timed_out"; fi ;;
      sizes)
        field value && [[ $value == /* ]] || exit 1
        if LC_ALL=C find "$value" -type f -printf '%s\n' >"$work/data"; then send_bytes
        else reply "$timed_out"; fi ;;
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
      timestamp)
        # The bundled filesystem has no set-mtime import. Apply the validated
        # release time to a complete staging tree before its atomic rename.
        field output && field value || exit 1
        if [[ $output != /* ]]; then output=$PWD/$output; fi
        if [[ $1 == build && ${output##*/} =~ ^\.pen-build-[0-9]+$ && ! -L $output &&
              $value =~ ^[0-9]+$ ]] &&
           find "$output" -depth -exec touch -m -h -d "@$value" -- {} +; then
          reply 0
        else
          reply 1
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
      spawn|spawn-packed)
        if [[ $op == spawn-packed ]]; then
          field digest && [[ $digest =~ ^[0-9a-f]{64}$ ]] || exit 1
          chmod 700 "$work/program-$digest"
        fi
        field cwd && field count && field env_count || exit 1
        [[ $cwd == /* && $count =~ ^[0-9]+$ && $env_count =~ ^[0-9]+$ ]] && ((env_count < count)) || exit 1
        argv=()
        for ((i=0;i<count;i++)); do field value; argv+=("$value"); done
        if [[ ! -f ${argv[env_count]} || ! -x ${argv[env_count]} ]]; then reply 1; continue; fi
        supervisor=$(realpath -- "$(type -P timeout)")
        [[ $supervisor != *=* ]] || exit 1
        : >"$work/$id.err"
        mkfifo "$work/in" "$work/out"
        (
          exec 3<&- 4>&-
          for fd in "${writers[@]}" "${readers[@]}"; do exec {fd}>&-; done
          cd -- "$cwd" || exit 1
          # Only the explicitly counted fields are assignments. Give env
          # a fixed executable so even a granted path containing '=' is
          # passed as the program to timeout, never another assignment.
          exec env -i -- "${argv[@]:0:env_count}" "$supervisor" -k 1 0 "${argv[@]:env_count}" 2>"$work/$id.err"
        ) <"$work/in" >"$work/out" &
        workers[id]=$!
        exec {fd}>"$work/in"
        writers[id]=$fd
        exec {fd}<"$work/out"
        readers[id]=$fd
        # A compiler can send a large Wasm module in a single burst.
        # Let the pipe hold one full plugin read when the OS permits it.
        # A short reply must still return immediately.
        if command -v pipesz >/dev/null; then
          pipesz -q -s 1048576 --stdin <&"$fd" || true
        fi
        rm "$work/in" "$work/out"
        reply 0 ;;
      write)
        field size
        [[ $size =~ ^[0-9]+$ ]] || exit 1
        # Drain the frame before writing, even if the child has exited.
        head -c "$size" <&3 >"$work/data"
        if [[ -z ${writers[id]:-} ]]; then reply 2
        elif timeout "$limit" cat "$work/data" >&"${writers[id]}"; then reply 0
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
  if ((audio)); then "$dir/pen-audio" <&3 >&4 || exit 1; fi
  if ((show)); then
    PEN_HDR="$hdr" PEN_SOFTWARE="$software" "$screen" <&3 >&4 || { kill "$pid" 2>/dev/null || true; wait "$pid" || true; exit 1; }
  elif ((gpu && !window)); then
    PEN_SOFTWARE="$software" "$dir/pen-gpu" <&3 >&4 || exit 1
  fi
  if ((http)); then
    "$dir/pen-socket" <&3 >&4 &
    local device=$!
    trap 'kill "$device" "$pid" 2>/dev/null || true' INT TERM
    wait "$device" || true
    trap - INT TERM
  else
    cat <&3
  fi
  exec 3<&- 4>&-
  local launch_status=0
  wait "$pid" || launch_status=$?
  cleanup_launch "$work" "$aot" "$link" "$net"
  trap - EXIT
  return "$launch_status"
}

# Run in a private directory. The host writes trusted, NUL-delimited plans
# and closes the compiler before the module workers or checkout checks run.
run_checkout_tests() (
  local compiler= backend= jobs next=1 show=1 completed index p f passed=0 failed=0
  local cwd seconds filter manifest
  local -a test_args=()
  local -A workers=()
  PEN_TEST_PLAN="$(mktemp -d /var/tmp/pen-tests-XXXXXXXX)"
  cleanup_suite() {
    local pid
    for pid in "${!workers[@]}"; do kill -TERM -- "-$pid" 2>/dev/null || true; done
    wait || true
    rm -rf -- "$PEN_TEST_PLAN"
  }
  trap cleanup_suite EXIT
  trap 'exit 130' INT TERM
  # Gdev alone can write about 800 MiB of staged Wasm over the full suite.
  local pen=("$dir/pen-bin" --output-limit 4294967296 --allow-files / --allow-env '*' --)
  (
    export PEN_TEST_PLAN PEN_TEST_CPUS="$(nproc)" PEN_TEST_AOT=0
    local value=${PEN_WTIME_AOT-1}
    if [[ -n $value && $value != 0 && ${value,,} != false &&
          -x $dir/test-aot && -x ${WTIME_AOT_BIN:-"$dir/test-compiler"} ]]; then
      PEN_TEST_AOT=1
    fi
    run_cli "$@"
  )
  [[ -f $PEN_TEST_PLAN/jobs ]] || exit 0
  read -r jobs <"$PEN_TEST_PLAN/jobs"
  [[ $jobs =~ ^[1-9][0-9]*$ ]] || exit 1
  if [[ -f $PEN_TEST_PLAN/1.plan ]]; then
    compiler=${WTIME_AOT_BIN:-"$dir/test-compiler"}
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
  fi
  cd -- "$PEN_TEST_PLAN"
  if [[ -f rejections ]]; then read -r passed <rejections; fi
  while [[ -f $next.wasm ]] || ((${#workers[@]})); do
    while ((${#workers[@]} < jobs)) && [[ -f $next.wasm ]]; do
      mkdir "$next"
      setsid bash "$dir/test-module.sh" "$next" "$compiler" "$backend" </dev/null >"$next/log" 2>&1 &
      workers[$!]=$next
      ((next+=1))
    done
    # Refill a slot as soon as any module finishes, but print in discovery order.
    if ! wait -n -p completed; then
      [[ -n ${completed:-} ]] || exit 1
      index=${workers[$completed]}
      echo "FAIL module $index (worker failed)" >>"$index/log"
      echo '0 1' >"$index/tally"
    fi
    index=${workers[$completed]}
    unset 'workers[$completed]'
    touch "$index/done"
    while [[ -f $show/done ]]; do
      cat "$show/log" >&2
      read -r p f <"$show/tally"
      [[ $p =~ ^[0-9]+$ && $f =~ ^[0-9]+$ ]] || exit 1
      passed=$((passed+p))
      failed=$((failed+f))
      ((show+=1))
    done
  done
  if ((next>1)) || [[ -f rejections ]]; then
    echo "guest tests: $passed passed, $failed failed" >&2
  fi
  if ((failed)); then exit 1; fi
  if [[ -f native ]]; then
    exec 5<native
    IFS= read -r -d '' cwd <&5
    IFS= read -r -d '' seconds <&5
    IFS= read -r -d '' filter <&5
    [[ $cwd == /* && $seconds =~ ^[1-9][0-9]*$ ]] || exit 1
    if [[ -n $filter ]]; then test_args+=("$filter"); fi
    test_args+=("--test-threads=$jobs")
    while IFS= read -r -d '' manifest <&5; do
      [[ $manifest == "$cwd/"* && $(realpath -e -- "$manifest") == "$manifest" ]] || exit 1
      (cd -- "$cwd" && PEN_EXECUTABLE="$dir/pen" PEN_TEST_PROJECT="$cwd" PEN_TEST_DEADLINE_SECONDS="$seconds" \
        exec cargo test --locked --manifest-path "$manifest" -- "${test_args[@]}") 5<&- || {
        echo "native tests $manifest failed" >&2
        exit 1
      }
    done
  fi
)

case "${1:-}" in
  test-guest|test-squid) run_checkout_tests "$@" ;;
  *) run_cli "$@" ;;
esac
