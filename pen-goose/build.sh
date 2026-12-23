#!/usr/bin/env bash
# Build Pen rewritten in Goose using goosew (Direct Wasm) and wtime-aot (x86-64/aarch64 AOT).
# The AOT executable needs no libc. The optional SDL2 device uses native Goose FFI.
#
# Usage:
#   bash pen-goose/build.sh              # optimized native build
#   bash pen-goose/build.sh --baseline   # fast cold x64 baseline build
#   bash pen-goose/build.sh --O0         # fast Goose dev build
#   bash pen-goose/build.sh --check      # type- and lifetime-check only
#   bash pen-goose/build.sh --guest-aot  # native guest test worker
#   bash pen-goose/build.sh --desktop    # AOT player and native Goose SDL2 device
#   bash pen-goose/build.sh --gpu        # Optional Linux WebGPU device (combine with --desktop)
#   bash pen-goose/build.sh --ray-query  # WebGPU with native ray queries, HDR and pipeline cache
#   bash pen-goose/build.sh --windows --cli  # Include the desktop development CLI with the player
#   bash pen-goose/build.sh --windows --desktop  # Cross-compile the Windows x64 player
#   bash pen-goose/build.sh --macos-arm64 --desktop  # Also --macos-x64
#   bash pen-goose/build.sh --audio      # Offline Opus codec for loudness (included with --desktop)
#   bash pen-goose/build.sh --http       # Linux socket device for web, visual review and relay
#   bash pen-goose/build.sh --network    # Include the socket worker for packaged players
#   bash pen-goose/build.sh --web        # WebGL2 and Web Audio via stdlib-web
#   bash pen-goose/build.sh --aarch64    # ARM64 CLI and player, optionally with --desktop, --gpu, --http or --guest-aot
#   bash pen-goose/build.sh --session    # native and web session module
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$here/.." && pwd)"
# Sibling repos may live next to the repo root or next to the main checkout when run from a worktree.
parent_root="$(cd "$repo_root/.." && pwd)"
grand_root="$(cd "$repo_root/../../.." 2>/dev/null && pwd || printf '%s' "$parent_root")"

opt_flag=""
aot_extra=()
check_only=0
arm=0
desktop=0
gpu=0
ray_query=0
http=0
audio=0
guest_aot=0
portable=""
developer=0
player_args=()
max_pages=524288
entry=main
output=pen
for arg in "$@"; do
  if [[ $arg == --cli ]]; then developer=1; continue; fi
  player_args+=("$arg")
  case "$arg" in
    --O0|-O0) opt_flag="-O0" ;;
    --O1|-O1) opt_flag="-O1" ;;
    --O2|-O2) opt_flag="-O2" ;;
    --aarch64) arm=1 ;;
    --windows|--macos-arm64|--macos-x64) portable=${arg#--} ;;
    --baseline) aot_extra+=(--baseline) ;;
    --check) check_only=1 ;;
    --desktop) desktop=1; audio=1 ;;
    --audio) audio=1 ;;
    --gpu) gpu=1 ;;
    --ray-query|--hdr) gpu=1; ray_query=1 ;;
    --http|--network) http=1 ;;
    --guest-aot) guest_aot=1 ;;
    # V8 supports a maximum of 262144 memory64 pages. Use exactly the
    # same module for the browser adapter and the native worker.
    --web) entry=browser; output=browser; max_pages=262144 ;;
    --player) entry=player; output=player ;;
    --session) entry=session; output=session; max_pages=262144 ;;
    --sync-protocol) entry=generate; output=generate ;;
    *)
      echo "pen-goose/build.sh: unknown option '$arg'" >&2
      exit 2
      ;;
  esac
done

if [[ -n $portable ]]; then
  if [[ $entry != main && $entry != player ]] || ((arm || ray_query)); then
    echo "pen-goose: select one player platform. Linux device options cannot be cross-linked." >&2
    exit 2
  fi
  if ((developer)); then
    if [[ $entry != main ]]; then echo "pen-goose: --cli already includes the player" >&2; exit 2; fi
    # Compile the matching player and devices once, before the CLI.
    bash "$here/build.sh" "${player_args[@]}"
  else
    entry=player
    output=player
  fi
elif ((developer)); then
  echo "pen-goose: --cli is for --windows, --macos-arm64 or --macos-x64" >&2
  exit 2
fi

# goosew divides the memory64 address space between the program's data
# regions. Leave room for a 256 MiB guest in a single region even in the
# full CLI. The native hosts back only the pages that are touched.
if [[ $entry == main || $entry == player ]]; then max_pages=4718592; fi

# Linux benefits from Goose inlining. For Windows the C backend and
# Zig can optimize a smaller module much more effectively. Avoid full
# wasm-opt -Oz here (it slows Gdev's 437-frame run by about half).
compact_player=()
# LLVM takes over ten minutes on the stack interpreter when every push
# carries its own growth code. Share that code in the C builds.
outline=()
if [[ -n $portable ]]; then outline=(--wasm-outline); fi
wasm_opt="${opt_flag:--O2}"
if ((developer)) && [[ -z $opt_flag ]]; then
  wasm_opt=-O0
  if command -v wasm-opt >/dev/null; then
    compact_player=(--duplicate-function-elimination --remove-unused-module-elements --dce --optimize-instructions
                    --precompute --simplify-locals)
  fi
fi
if [[ $entry == player && -z $opt_flag && ( -z $portable || $portable == windows ) ]]; then
  if (( ${#aot_extra[@]} == 0 )); then
    if [[ $portable == windows ]]; then wasm_opt=-O0; fi
    if command -v wasm-opt >/dev/null; then
      compact_player=(--duplicate-function-elimination --remove-unused-module-elements --dce --optimize-instructions)
      if [[ $portable == windows ]]; then
        compact_player+=(--precompute --simplify-locals)
      fi
    fi
  fi
fi
opt_flag="${opt_flag:--O2}"

resolve_goosew() {
  set -e  # Bash clears errexit in command substitutions.
  if [[ -n "${GOOSEW_BIN:-}" && -x "$GOOSEW_BIN" ]]; then
    printf '%s\n' "$GOOSEW_BIN"
    return 0
  fi
  for cand in \
    "$parent_root/goose-to-wasm/build/bin/goosew" \
    "$grand_root/goose-to-wasm/build/bin/goosew" \
    "$HOME/src/goose-to-wasm/build/bin/goosew" \
    "$here/toolchain/goosew/bin/goosew"; do
    if [[ -x "$cand" ]]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  if command -v goosew >/dev/null 2>&1; then
    command -v goosew
    return 0
  fi
  # Fetch pinned goose-to-wasm release if none found locally.
  local ver="${GOOSEW_VERSION:-v2026.6-18}"
  local os arch asset
  os="$(uname -s)"
  arch="$(uname -m)"
  case "$os:$arch" in
    Linux:x86_64|Linux:amd64) asset="goose-to-wasm-${ver}-linux-x64.tar.gz" ;;
    Darwin:arm64|Darwin:aarch64) asset="goose-to-wasm-${ver}-macos-arm64.tar.gz" ;;
    Darwin:x86_64) asset="goose-to-wasm-${ver}-macos-x64.tar.gz" ;;
    *)
      echo "pen-goose/build.sh: set GOOSEW_BIN (no prebuilt goosew for $os:$arch)" >&2
      exit 1
      ;;
  esac
  mkdir -p "$here/toolchain"
  local tmp="$here/toolchain/$asset"
  curl -fsSL "https://github.com/mewhhaha/goose-to-wasm/releases/download/${ver}/${asset}" -o "$tmp"
  if [[ "$asset" == goose-to-wasm-v2026.6-18-linux-x64.tar.gz ]]; then
    echo "39083d4f19847448574878d76729a34098663450b2c7aaeeaa92371bdce6963c  $tmp" | sha256sum --check --quiet >&2
  fi
  mkdir -p "$here/toolchain/goosew"
  tar -xzf "$tmp" --strip-components=1 -C "$here/toolchain/goosew"
  rm -f "$tmp"
  printf '%s\n' "$here/toolchain/goosew/bin/goosew"
}

if ((arm)) && [[ $entry != main && $entry != player ]]; then
  echo "pen-goose: --aarch64 supports the CLI and player builds." >&2
  exit 2
fi
GOOSEW="$(resolve_goosew)"
mkdir -p "$here/out"
backend=x64
bin="$here/out"
if [[ -n $portable ]]; then
  bin="$here/out/$portable"
  mkdir -p "$bin"
fi

case "$(uname -m)" in
  aarch64|arm64) backend=aarch64 ;;
esac
if ((arm)); then
  backend=aarch64
  bin="$here/out/aarch64"
  mkdir -p "$bin"
fi

if [[ $entry == main || $entry == player ]]; then
  stamp=$(cd "$here"; export LC_ALL=C; sha256sum src/*.goose src/neural_*.wgsl src/neural_model.bin src/sharc_read.wgsl ../crates/pen-render/src/shaders/sharc.wgsl platform/native/*.goose platform/portable/*.goose platform/portable/*/*.goose access.sh arguments.sh play.sh aot.sh movie.sh link.sh kernel.sh | sha256sum)
fi
# Keep the release label as data, including quotes and line breaks.
# An explicitly empty PEN_BUILD differs from an unlabeled build.
# Cross-builds share these files. Publish only complete extracts so a
# concurrent compiler cannot embed a shader while awk is writing it.
generated=$(mktemp -d "$here/out/.generated-XXXXXXXX")
trap 'rm -rf "$generated"' EXIT
if [[ -n ${PEN_BUILD+x} ]]; then
  printf '1%s' "$PEN_BUILD" > "$generated/build-label"
else
  printf 0 > "$generated/build-label"
fi
# The offline review page shares the reference player's style and controls.
for part in STYLE SCRIPT; do
  awk -v part="$part" '
    $0 ~ ("^const " part ": &str = r#\"") { emit=1; sub(/^[^"]*"/,"") }
    emit && /^"#;$/ { found=1; exit }
    emit {print}
    END {if (!found) exit 1}
  ' "$repo_root/crates/pen/src/review.rs" > "$generated/review-$part.html"
done
# Some of the shared shaders are literals in the reference renderer.
# Extract these at build time so only WGSL goes into the player.
extract_shader() {
  local name="$1" source="$2" dest="$generated/$3.wgsl"
  awk -v name="$name" '
    $0 ~ ("^(pub )?const " name ": .*r#\"$") { emit=1; next }
    emit && /^"#;$/ { found=1; exit }
    emit {print}
    END {if (!found) exit 1}
  ' "$repo_root/crates/pen-render/src/$source.rs" > "$dest"
  test -s "$dest"
}
extract_shader TONEMAP_SUITE_WGSL tonemap tonemap-suite
extract_shader PACK_WGSL surface_atlas pack-tile
extract_shader RC2D_EMITTER_RASTER_WGSL renderer/wired_passes/render2d light-emitters
extract_shader ALPHA_BLIT_WGSL renderer/wired_passes/render2d light-overlay
extract_shader COPY_BLIT_WGSL renderer/wired_passes/mod light-copy
extract_shader COOKIE_PACK_WGSL lights pack-cookie
extract_shader OIT_SHADER_HELPERS_WGSL oit oit-helpers
awk '
  /^const SCENE: .*"struct Scene / { emit=1; sub(/^[^"]*"/, "") }
  emit && /^";$/ { found=1; exit }
  emit {print}
  END {if (!found) exit 1}
' "$repo_root/crates/pen-render/src/volume.rs" > "$generated/volume-scene.wgsl"

mv -f "$generated"/* "$here/out/"
rmdir "$generated"
trap - EXIT

if [[ "$entry" == main && -z $portable ]]; then
  device_cc=("${CC:-cc}")
  # A distribution's C startup objects can require a newer CPU than
  # the shipped game. Use a baseline Linux sysroot where available.
  if [[ $backend == x64 && -z ${CC:-} && $(uname -s) == Linux ]] && command -v zig >/dev/null 2>&1; then
    device_cc=(zig cc -target x86_64-linux-gnu.2.28)
  elif [[ $backend == aarch64 && $(uname -m) != aarch64 && $(uname -m) != arm64 ]]; then
    # Native devices dynamically load the target's SDL2, Opus and D-Bus.
    if [[ -n ${AARCH64_CC:-} ]]; then device_cc=("$AARCH64_CC")
    elif command -v zig >/dev/null 2>&1; then device_cc=(zig cc -target aarch64-linux-gnu.2.28)
    else device_cc=(aarch64-linux-gnu-gcc)
    fi
  fi
fi

native_c() { python3 "$here/tools/native_c.py" "$GOOSEW" "$@"; }

publish_device() {
  # The packaged ARM devices and the optional CLI asset checker must match the host.
  if [[ $backend == aarch64 || $1 == pen-gpu ]]; then
    printf 'pen-goose-%s-v1:%s' "$2" "${stamp%% *}" >>"$bin/$1.new"
  fi
  mv "$bin/$1.new" "$bin/$1"
}

if [[ "$guest_aot" == 1 && "$entry" == main && -z $portable ]]; then
  if [[ "$check_only" == 1 ]]; then
    "$GOOSEW" --check "$here/src/test_aot.goose"
    "$GOOSEW" --check "$here/src/aot_callback.goose"
    "$GOOSEW" --check "$here/src/guest_aot.goose"
  else
    native_c "$here/src/test_aot.goose" "$bin/test_aot.c" "$opt_flag"
    "${device_cc[@]}" "$opt_flag" "$bin/test_aot.c" -lm -ldl -pthread -o "$bin/test-aot.new"
    mv "$bin/test-aot.new" "$bin/test-aot"
    native_c "$here/src/aot_callback.goose" "$bin/aot_callback.c" "$opt_flag" --shared --standalone \
      --header "$bin/aot_callback.h"
    "${device_cc[@]}" "$opt_flag" -fPIC -shared "$bin/aot_callback.c" -ldl -lm -pthread -o "$bin/libpen-aot-callback.so.new"
    publish_device libpen-aot-callback.so callback
    native_c "$here/src/guest_aot.goose" "$bin/guest_aot.c" "$opt_flag"
    "${device_cc[@]}" "$opt_flag" "$bin/guest_aot.c" -ldl -lm -pthread -Wl,-rpath,'$ORIGIN' -o "$bin/pen-guest.new"
    publish_device pen-guest guest
  fi
fi

if [[ "$entry" == main && -z $portable ]]; then
  for device in socket audio access window; do
    if [[ ($device == access || $device == window) && "$desktop" == 0 ]]; then continue; fi
    if [[ "$device" == socket && "$http" == 0 || "$device" == audio && "$audio" == 0 ]]; then continue; fi
    if [[ "$check_only" == 1 ]]; then
      "$GOOSEW" --check "$here/src/${device}_device.goose"
      continue
    fi
    flags=()
    if [[ $device == window ]]; then flags=('-Wl,-rpath,$ORIGIN'); fi
    native_c "$here/src/${device}_device.goose" "$bin/$device.c" "$opt_flag"
    "${device_cc[@]}" "$opt_flag" "$bin/$device.c" -lm -ldl -pthread "${flags[@]}" -o "$bin/pen-$device.new"
    publish_device "pen-$device" "$device"
  done
fi

if [[ "$gpu" == 1 && "$entry" == main && -z $portable ]]; then
  # Share compiler arguments and device stamps. Keep the GPU build's
  # scratch variables and check-only exit local to its subshell.
  (source "$here/gpu-build.sh")
fi

if [[ "$entry" == browser || "$entry" == session ]]; then
  root="$(cd "$(dirname "$(readlink -f "$GOOSEW")")/.." && pwd)"
  if [[ ! -d "$root/stdlib-web" ]]; then root="$(dirname "$root")"; fi
fi

if [[ "$entry" == browser ]]; then
  if [[ ! -f "$root/host/web/index.js" || ! -d "$root/stdlib-web" ]]; then
    echo "pen-goose: --web needs a goosew release with stdlib-web and host/web" >&2
    exit 1
  fi
  if [[ "$check_only" == 1 ]]; then
    "$GOOSEW" --stdlib "$root/stdlib-web" --check "$here/src/browser.goose"
    "$GOOSEW" --stdlib "$root/stdlib-web" --check "$here/src/browser_2d.goose"
    "$GOOSEW" --stdlib "$root/stdlib-web" --check "$here/src/browser_check.goose"
    exec "$GOOSEW" --stdlib "$root/stdlib-web" --check "$here/src/browser_compact.goose"
  fi
  dest="$here/out/browser"
  mkdir -p "$dest"
  for profile in "" "_compact" "_2d"; do
    "$GOOSEW" "$here/src/browser$profile.goose" --stdlib "$root/stdlib-web" --target wasm-direct \
      --wasm-memory64 --wasm-max-pages "$max_pages" --wasm-fixed-regions "$opt_flag" -o "$dest/player$profile.wasm"
  done
  # goosew v2026.6-18 emits an invalid byte comparison for this module at -O2.
  "$GOOSEW" "$here/src/browser_check.goose" --stdlib "$root/stdlib-web" --target wasm-direct \
    --wasm-memory64 --wasm-max-pages "$max_pages" --wasm-fixed-regions -O1 -o "$dest/pen_web_bg.wasm"
  cp "$root"/host/web/*.js "$root/LICENSE" "$here/web/index.html" "$here/web/pen_web.js" "$here/web/player.js" "$here/web/loose.js" "$here/web/device.js" "$here/web/device_worker.js" "$here/web/calls.js" "$here/web/call_worker.js" "$here/web/webgpu.js" "$here/web/accessibility.js" "$here/web/kernels.js" "$here/web/engine.js" "$here/web/sound.js" "$here/web/speaker.js" "$here/web/storage.js" "$dest/"
  echo "pen-goose: built $dest/player.wasm with the Goose web standard library"
  exit 0
fi

# Only the CLI links private core modules for language plugins. Give goosew
# the pinned runtime sources alongside its own unmodified standard library.
modules=()
if [[ $entry == main ]]; then
  sources=$(bash "$here/wtime.sh" "$GOOSEW" --sources)
  stdlib="$(dirname "$(realpath "$GOOSEW")")/stdlib"
  if [[ ! -f $stdlib/std.goose ]]; then stdlib="$(dirname "$stdlib")/../stdlib"; fi
  module_dir=$(mktemp -d "$here/out/.modules-XXXXXXXX")
  trap 'rm -rf "$module_dir"' EXIT
  ln -s "$stdlib"/* "$sources"/{types,validate,decode,runtime,wasi,component,aot,http2,tls} "$module_dir/"
  modules=(--stdlib "$module_dir")
fi

if [[ -n $portable ]]; then
  sources=$(bash "$here/wtime.sh" "$GOOSEW" --sources)
  cross=(python3 "$here/tools/portable.py" "$portable" "$bin" "$GOOSEW" "$sources" "${stamp%% *}")
  if ((developer)); then
    cross+=(--cli)
    if ((guest_aot)); then cross+=(--guest-aot); fi
  else
    if ((desktop)); then cross+=(--desktop); fi
    if ((guest_aot)); then cross+=(--guest-aot); fi
    if ((http)); then cross+=(--network); fi
    if ((gpu)); then cross+=(--gpu); fi
  fi
  if ((${#aot_extra[@]})); then cross+=(--baseline); fi
  if ((check_only)); then "${cross[@]}" --check; fi
fi
if [[ "$check_only" == 1 ]]; then
  echo "pen-goose: checking with $GOOSEW"
  "$GOOSEW" "${modules[@]}" --check "$here/src/$entry.goose"
  if [[ $entry == main && $backend == aarch64 && -z $portable ]]; then bash "$here/build.sh" "$@" --player; fi
  exit 0
fi
WTIME_AOT=$(bash "$here/wtime.sh" "$GOOSEW" ${portable:+--portable})
if [[ $entry == main && $arm == 0 && -z $portable ]]; then
  # The compiler launcher finds wtime-aot.elf relative to its real path.
  ln -sfn "$WTIME_AOT" "$bin/test-compiler"
  if ((guest_aot)); then
    guest_compiler=$(bash "$here/wtime.sh" "$GOOSEW" --portable)
    ln -sfn "$guest_compiler" "$bin/guest-compiler"
    ln -sfn "$here/tools/guest.py" "$bin/guest.py"
  fi
fi

echo "pen-goose: compiling Goose -> Direct Wasm64 ($wasm_opt) via $GOOSEW"
"$GOOSEW" "${modules[@]}" "$here/src/$entry.goose" \
  --target wasm-direct \
  --wasm-bundled-host \
  --wasm-memory64 \
  --wasm-max-pages "$max_pages" \
  --wasm-fixed-regions \
  --cache-dir "$bin/.goose-cache" \
  "${outline[@]}" \
  "$wasm_opt" \
  -o "$bin/${output}.wasm"

if ((${#compact_player[@]})); then
  echo "pen-goose: compacting $output.wasm with wasm-opt"
  wasm-opt --all-features "$bin/$output.wasm" "${compact_player[@]}" --vacuum -o "$bin/$output.compact.wasm"
  mv -f "$bin/$output.compact.wasm" "$bin/$output.wasm"
fi

if [[ -n $portable ]]; then
  echo "pen-goose: compiling $portable with the Goose wtime-aot C backend and Zig"
  "${cross[@]}" --compiler "$WTIME_AOT"
  exit 0
fi

# Keep the shipping player portable even on a newer build machine.
if [[ $entry == player && $backend == x64 ]]; then aot_extra+=(--target-cpu x86-64-v2); fi

echo "pen-goose: compiling Direct Wasm -> native ELF (--backend $backend) via $WTIME_AOT"
"$WTIME_AOT" "$bin/${output}.wasm" \
  --backend "$backend" \
  "${aot_extra[@]}" \
  -o "$bin/${output}-bin.new"
# Leave a role and source fingerprint after the ELF image so the CLI can
# compare a supplied runtime without starting it. No build paths or flags.
if [[ $entry == main || $entry == player ]]; then
  role=cli
  if [[ $entry == player ]]; then role=player; fi
  printf 'pen-goose-%s-v1:%s' "$role" "${stamp%% *}" >>"$bin/${output}-bin.new"
fi
mv -f "$bin/${output}-bin.new" "$bin/${output}-bin"
chmod +x "$bin/${output}-bin"

if [[ "$entry" == player ]]; then exit 0; fi

if [[ "$entry" == session ]]; then
  # Decoding JSON source maps pulls in Goose's floating point helpers.
  # Keep the independent session free of browser UI and filesystem APIs.
  mkdir -p "$bin/session-host"
  cp "$root"/host/web/{float,math,memory}.js "$root/LICENSE" "$bin/session-host/"
  printf '%s\n' '{"type":"module"}' > "$bin/session-host/package.json"
  cp "$here/web/guest.mjs" "$bin/guest.mjs"
  echo "pen-goose: built $bin/session.wasm and $bin/session-bin"
  exit 0
fi

if [[ "$entry" == generate ]]; then
  exec "$bin/generate-bin" --allow-files "$repo_root" -- "$repo_root/protocol/schema.json" "$here/src/packets.goose"
fi

bash "$here/build.sh" "$@" --player

# Convenience launcher granting filesystem access for normal CLI use while keeping
# out/pen-bin directly invocable with strict --allow-files sandboxing.
install -m 644 "$here/dev.sh" "$bin/dev.sh"
install -m 644 "$here/test-module.sh" "$bin/test-module.sh"
install -m 644 "$here/link.sh" "$bin/link.sh"
install -m 644 "$here/movie.sh" "$bin/movie.sh"
install -m 644 "$here/mods.sh" "$bin/mods.sh"
install -m 644 "$here/access.sh" "$bin/access.sh"
install -m 644 "$here/kernel.sh" "$bin/kernel.sh"
install -m 644 "$here/aot.sh" "$bin/aot.sh"
# Ship self-contained launchers, including the same argument handling
# in an extracted game where there is no CLI installation.
install_launcher() {
  sed "/^set -euo pipefail$/r $here/arguments.sh" "$here/$1.sh" >"$bin/$2.new"
  chmod 755 "$bin/$2.new"
}
install_launcher launch pen
install_launcher play play
mv -f "$bin/pen.new" "$bin/pen"
mv -f "$bin/play.new" "$bin/play"

echo "pen-goose: built $bin/${output}.wasm and $bin/pen-bin (wrapper: $bin/pen)"
