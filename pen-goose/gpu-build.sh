#!/usr/bin/env bash
# Sourced by build.sh. The platform library and its ABI declarations come
# from one release. The optional ray-query build adds C bindings to wgpu-native.
set -euo pipefail

out="$bin"
arch=x86_64
if [[ $backend == aarch64 ]]; then arch=aarch64; fi
src="$out/gpu-src"
version=v29.0.1.1
cache="$here/toolchain/wgpu-$version"
case "$(uname -s)-$arch" in
  Linux-x86_64) sha=95a4d90c071005a98d03eab348beaa6b07e16eb00d1dcdb9f8348f75eb97ec5a ;;
  Linux-aarch64) sha=015fcdf1dbae82e614a783cc38017e5399ae0927a889fe9b69c9b664bc61b47a ;;
  *) echo "pen-goose: --gpu needs 64-bit Linux on x86 or ARM" >&2; exit 1 ;;
esac
archive="wgpu-linux-$arch-release.zip"
mkdir -p "$src" "$cache"
if [[ ! -f "$cache/$archive" ]]; then
  curl -fsSL "https://github.com/gfx-rs/wgpu-native/releases/download/$version/$archive" -o "$cache/$archive.part"
  mv "$cache/$archive.part" "$cache/$archive"
fi
echo "$sha  $cache/$archive" | sha256sum --check --quiet
python3 - "$cache/$archive" "$src" <<'PY'
from pathlib import Path
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1]) as archive:
    for name in ("include/webgpu/webgpu.h", "include/webgpu/wgpu.h", "lib/libwgpu_native.so"):
        Path(sys.argv[2], Path(name).name).write_bytes(archive.read(name))
PY

# Use a private import directory for the generated records. The regular
# CLI, browser and software player never import the native FFI declarations.
cp "$here"/src/*.goose "$src/"
cp "$here/platform/native/engine.goose" "$src/"
cp "$here/shaders/decode.wgsl" "$src/"
ln -sfn "$(realpath "$GOOSEW")" "$src/goosew"
python3 "$here/tools/webgpu_abi.py" "$src/wgpu.h" "$here/src/gpu_native.goose" >"$src/webgpu_abi.goose"
devices=(gpu_device)
if [[ $desktop == 1 ]]; then devices+=(window_gpu); fi
if [[ $check_only == 1 ]]; then
  "$GOOSEW" --check "$src/gpu_callbacks.goose"
  for name in "${devices[@]}"; do "$GOOSEW" --check "$src/$name.goose"; done
  exit 0
fi
if ((ray_query)); then
  # Match the extension ABI provided by the caller's patched wgpu-native.
  cp "${PEN_WGPU_NATIVE:?--ray-query needs PEN_WGPU_NATIVE pointing to a compatible libwgpu_native.so}" "$src/libwgpu_native.so"
fi
echo "pen-goose: building the WebGPU device with wgpu-native $version"
native_c "$src/gpu_callbacks.goose" "$src/callbacks.c" "$opt_flag" --shared --standalone \
  --header "$src/callbacks.h"
"${device_cc[@]}" "$opt_flag" -fPIC -shared "$src/callbacks.c" -ldl -lm -pthread -o "$out/libpen-gpu-callbacks.so.new"
publish_device libpen-gpu-callbacks.so gpu-callbacks
mv -f "$src/libwgpu_native.so" "$out/libwgpu_native.so"
cp "$here/LICENSE.WGPU" "$out/"
for name in "${devices[@]}"; do
  target=pen-gpu
  if [[ $name == window_gpu ]]; then target=pen-window-gpu; fi
  native_c "$src/$name.goose" "$src/$name.c" "$opt_flag"
  # Bind standard entry points at startup. Dynamic lookup per draw
  # would repeat dlopen and dlsym thousands of times on large scenes.
  "${device_cc[@]}" "$opt_flag" -ffp-contract=off "$src/$name.c" -ldl -lm -pthread -Wl,-rpath,'$ORIGIN' \
    -L"$out" -lwgpu_native -lpen-gpu-callbacks -o "$out/$target.new"
  if [[ $backend == aarch64 && $target == pen-window-gpu ]]; then
    # Bind this player to the exact platform library used at link time.
    digest=$(sha256sum <"$out/libwgpu_native.so")
    printf '%s' "${digest%% *}" >>"$out/$target.new"
  fi
  publish_device "$target" "${target#pen-}"
done
