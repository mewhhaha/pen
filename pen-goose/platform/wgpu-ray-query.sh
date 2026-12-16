#!/usr/bin/env bash
# Keep the public C ABI of wgpu-native v29.0.1.1 and build it with
# Pen's wgpu-core 30 for display color spaces, acceleration structures,
# a pipeline cache and offline WGSL validation.
set -euo pipefail
cache=$1
src=$2
arch=$3
here=$(cd "$(dirname "$0")" && pwd)
rev=6aed50955d934ac36049ba8d002034841633ae02
patches=("$here/wgpu-ray-query.patch" "$here/wgpu-display.patch" "$here/wgpu-cache.patch" "$here/wgpu-validation.patch")
target="$arch-unknown-linux-gnu"
digest=$(cat "${patches[@]}" | sha256sum)
tree="$cache/ray-$rev-${digest%% *}"
exec 9>"$cache/ray.lock"
flock 9
if [[ ! -d $tree ]]; then
    tmp=$(mktemp -d "$cache/.ray-XXXXXXXX")
    trap 'rm -rf "$tmp"' EXIT
    git init -q "$tmp/git"
    git -C "$tmp/git" fetch --no-tags --depth=1 -q https://github.com/gfx-rs/wgpu-native.git "$rev"
    mkdir "$tmp/source"
    git -C "$tmp/git" archive "$rev" | tar xf - -C "$tmp/source"
    # Both headers come from the verified release archive. Use the
    # project toolchain when Cargo is invoked from the Pen directory.
    cmp "$src/wgpu.h" "$tmp/source/ffi/wgpu.h"
    mkdir -p "$tmp/source/ffi/webgpu-headers"
    cp "$src/webgpu.h" "$tmp/source/ffi/webgpu-headers/"
    for file in "${patches[@]}"; do
        patch -s -d "$tmp/source" -p1 --fuzz=0 <"$file"
    done
    mv "$tmp/source" "$tree"
fi
build=(cargo build --target "$target")
if [[ $arch == x86_64 && -z ${CC:-} && -z ${CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER:-} ]] &&
    command -v cargo-zigbuild >/dev/null 2>&1 && command -v zig >/dev/null 2>&1; then
    build=(cargo zigbuild --target "$target.2.28")
elif [[ $arch == aarch64 && $(uname -m) == x86_64 ]]; then
    if [[ -n ${AARCH64_CC:-} ]]; then
        export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER="$AARCH64_CC"
    elif command -v cargo-zigbuild >/dev/null 2>&1 && command -v zig >/dev/null 2>&1; then
        build=(cargo zigbuild --target "$target.2.28")
    else
        export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER=aarch64-linux-gnu-gcc
    fi
fi
"${build[@]}" --manifest-path "$tree/Cargo.toml" --target-dir "$cache/target" \
    --locked --release --no-default-features --features wgsl,spirv,glsl,vulkan,gles
cp "$cache/target/$target/release/libwgpu_native.so" "$src/"
