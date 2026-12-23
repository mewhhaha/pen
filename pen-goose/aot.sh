# Linux guest launcher shared by the development CLI and desktop player.
# wtime-aot has no spawn primitive. The host writes commands and numeric
# packets to each guest's private FIFO and waits for replies on stdin.

# A compiled guest has the current user's permissions. Only enable reuse
# inside an owned cache, and include the actual compiler and the native
# CPU features in the identity handed to the Goose host.
aot_cache_path() (
  local cache="${XDG_CACHE_HOME:-}" part bits features digest leaf=$1
  [[ $cache == /* ]] || cache="${HOME:?}/.cache"
  [[ $cache == /* ]] || return 1
  umask 077
  mkdir -p -- "$cache/pen/wasm/$leaf" || return 1
  for part in "$cache" "$cache/pen" "$cache/pen/wasm" "$cache/pen/wasm/$leaf"; do
    [[ -O $part && ! -L $part ]] || return 1
    bits=$(stat -c %a -- "$part") || return 1
    (( (8#$bits & 022) == 0 )) || return 1
  done
  features=$(grep -m1 -E '^(flags|Features)[[:space:]]*:' /proc/cpuinfo) || return 1
  # The Goose launcher prefers a host-specific compiler ELF when
  # installed. A change to either the launcher or its ELF invalidates reuse.
  digest=$(sha256sum <"$guest_compiler") || return 1
  if [[ -x $guest_compiler.host.elf ]]; then
    digest+=$(sha256sum <"$guest_compiler.host.elf") || return 1
  elif [[ -f $guest_compiler.elf ]]; then
    digest+=$(sha256sum <"$guest_compiler.elf") || return 1
  fi
  # A guest for Windows or macOS comes from the cross compiler.
  if [[ -f $dir/guest-compiler ]]; then
    digest+=$(sha256sum <"$dir/guest-compiler") || return 1
  fi
  digest=$(printf '%s\n' "$guest_backend" "$features" "$digest" | sha256sum) || return 1
  [[ -w $cache/pen/wasm/$leaf ]] || return 1
  printf '%s/%.64s' "$cache/pen/wasm/$leaf" "$digest"
)

# Only offer worker pipes from a development build. The host chooses
# the guest backend after checking the module and its trace protocol.
aot_preferred() {
  local flag value=${PEN_WTIME_AOT-1}
  [[ -n $value && $value != 0 && ${value,,} != false ]] || return 1
  case "${1:-}" in
    --web-host) return 1 ;;
    run|-*) ;;
    bench|packets|diverge|test) [[ -v PEN_WTIME_AOT ]] || return 1 ;;
    *) return 1 ;;
  esac
  for flag in "$@"; do
    case "$flag" in --no-wasm-cache|--dev-session) return 1 ;; esac
  done
  [[ -x $dir/pen-guest && -f $dir/libpen-aot-callback.so && -x ${WTIME_AOT_BIN:-"$dir/test-compiler"} ]]
}

aot_prepare() {
  local root=$1
  guest_compiler=${WTIME_AOT_BIN:-"$dir/test-compiler"}
  if [[ ! -x $dir/pen-guest || ! -f $dir/libpen-aot-callback.so ||
        ( ! -f $dir/module.sha256 && ! -x $guest_compiler ) ]]; then
    echo "Build the guest worker with just pen-goose --guest-aot first" >&2
    return 1
  fi
  case "$(uname -m)" in
    x86_64) guest_backend=x64 ;;
    aarch64) guest_backend=aarch64 ;;
    *) echo "Unsupported guest AOT architecture" >&2; return 1 ;;
  esac
  export PEN_GUEST_AOT="$root/aot"
  mkdir -p "$PEN_GUEST_AOT"/{1,2}
  mkfifo "$PEN_GUEST_AOT"/{1,2}/requests
  if [[ -f $dir/module.sha256 ]]; then
    test -s "$dir/guest.so"
    cp "$dir/module.sha256" "$PEN_GUEST_AOT/"
    ln -s "$dir/guest.so" "$PEN_GUEST_AOT/1/guest.so"
    ln -s "$dir/guest.so" "$PEN_GUEST_AOT/2/guest.so"
    guest_compiler=""
  else
    guest_compiler="$(readlink -f "$guest_compiler")"
    # The checkout's independent console never occupies either game slot.
    mkdir "$PEN_GUEST_AOT/3"
    mkfifo "$PEN_GUEST_AOT/3/requests"
  fi
}

aot_serve() {
  local mode flags cpu sum backend path
  local -a target
  cd "$PEN_GUEST_AOT/$1"
  while read -r mode flags cpu; do
    if [[ $mode == copy ]]; then
      # Keep the active library immutable if a later compile targets this
      # slot. Both slots already refer to the same file in a shipped game.
      if [[ -f ../module.sha256 ]] || cp --reflink=auto "../$((3-$1))/guest.so" guest.so; then
        printf '\0\0\0\0'
      else
        printf '\377\377\377\377'
      fi
      continue
    fi
    if [[ $mode == identity ]]; then
      if path=$(aot_cache_path guest-v1 2>/dev/null); then
        printf '%s' "${path##*/}"
      else
        printf '%64s' ''
      fi
      continue
    fi
    if [[ $mode == hash && ( $flags == game.wasm || $flags == guest.so ) ]]; then
      if sum=$(sha256sum <"$flags"); then printf '%.64s' "$sum"; else printf '%64s' ''; fi
      continue
    fi
    if [[ $mode == build ]]; then
      case "$flags" in
        windows|macos-x64|macos-arm64)
          if [[ -n $guest_compiler ]] && python3 "$dir/guest.py" "$flags" "$dir/guest-compiler" "$cpu" </dev/null >&2; then
            printf '\0\0\0\0'
          else
            printf '\377\377\377\377'
          fi
          continue ;;
      esac
      backend=$guest_backend
      if [[ $flags == 183 ]]; then backend=aarch64; fi
      target=()
      if [[ -n $cpu ]]; then target=(--target-cpu "$cpu"); fi
      if [[ -z $guest_compiler ]] || ! "$guest_compiler" game.wasm --backend "$backend" "${target[@]}" --cdylib -o guest.so </dev/null >&2; then
        printf '\377\377\377\377'
        continue
      fi
      printf '\0\0\0\0'
      continue
    elif [[ $mode != reuse ]]; then
      printf '\377\377\377\377'
      return 1
    fi
    if "$dir/pen-guest" "$flags"; then
      printf '\0\0\0\0'
    elif [[ $? == 142 ]]; then
      # SIGALRM terminated only this invocation. Keep the slot for restore.
      printf '\374\377\377\377'
    else
      printf '\377\377\377\377'
    fi
  done
}

# Keep the writer endpoints open between packets. A closed endpoint ends
# the corresponding worker even if the player exited before sending Stop.
aot_start() {
  aot_serve 1 <"$PEN_GUEST_AOT/1/requests" &
  guest_one=$!
  exec 5>"$PEN_GUEST_AOT/1/requests"
  aot_serve 2 5>&- <"$PEN_GUEST_AOT/2/requests" &
  guest_two=$!
  exec 6>"$PEN_GUEST_AOT/2/requests"
  if [[ -p $PEN_GUEST_AOT/3/requests ]]; then
    aot_serve 3 5>&- 6>&- <"$PEN_GUEST_AOT/3/requests" &
    guest_tools=$!
    exec 9>"$PEN_GUEST_AOT/3/requests"
  fi
}

aot_stop() {
  exec 5>&- 6>&- 9>&-
  if [[ -n ${guest_tools:-} ]]; then wait "$guest_tools" || true; fi
  if [[ -n ${guest_one:-} ]]; then wait "$guest_one" || true; fi
  if [[ -n ${guest_two:-} ]]; then wait "$guest_two" || true; fi
}
