# Linux guest launcher shared by the development CLI and desktop player.
# wtime-aot has no spawn primitive. The host writes commands and numeric
# packets to each guest's private FIFO and waits for replies on stdin.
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
  local mode flags cpu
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
    if [[ $mode == compile || $mode == build ]]; then
      target=()
      if [[ -n $cpu ]]; then target=(--target-cpu "$cpu"); fi
      if [[ -z $guest_compiler ]] || ! "$guest_compiler" game.wasm --backend "$guest_backend" "${target[@]}" --cdylib -o guest.so </dev/null >&2; then
        printf '\377\377\377\377'
        continue
      fi
      if [[ $mode == build ]]; then printf '\0\0\0\0'; continue; fi
    elif [[ $mode != reuse ]]; then
      printf '\377\377\377\377'
      return 1
    fi
    if "$dir/pen-guest" "$flags"; then
      printf '\0\0\0\0'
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
