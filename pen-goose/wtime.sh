#!/usr/bin/env bash
# Build the Goose compiler from a pinned mewhhaha/wtime release (v0.18.40).
# The temporary bootstrap and the final compiler use the same Goose source.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
rev=842267c0368a9bf7a3881a284f8f2ea1a7fc252f
goosew=$(realpath "$1")
root="$here/toolchain"
mkdir -p "$root"
case $(uname -sm) in
  'Linux x86_64') backend=x64 ;;
  'Linux aarch64') backend=aarch64 ;;
  *) echo "pen-goose: building wtime requires a Linux x64 or ARM64 host" >&2; exit 1 ;;
esac
# Serialize first use across the CLI, player and protocol generator builds.
exec 9>"$root/wtime.lock"
flock 9
tmp=$(mktemp -d "$root/.wtime-XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
# The changes of wtime pull request 60. The CLI links these runtime sources
# too, so they are part of the cached checkout. Drop the patch once a wtime
# release includes them.
returns="$here/platform/wtime-returns.patch"
change=$(sha256sum <"$returns")
sources="$root/wtime-src-$rev-${change:0:12}"
if [[ ! -d $sources ]]; then
    # Export only committed files, even when the sibling tree has local edits.
    source_dir=${WTIME_REPO:-"$HOME/src/wtime"}
    if ! git -C "$source_dir" cat-file -e "$rev^{commit}" 2>/dev/null; then
        source_dir="$tmp/repo"
        git init -q "$source_dir"
        git -C "$source_dir" fetch -q --depth=1 https://github.com/mewhhaha/wtime.git "$rev" >&2
    fi
    mkdir "$tmp/archive"
    git -C "$source_dir" archive "$rev" src scripts/build.py scripts/wtime-aot.sh | tar xf - -C "$tmp/archive"
    patch -s -d "$tmp/archive" -p1 --fuzz=0 <"$returns" >&2
    mv "$tmp/archive" "$sources"
fi
if [[ ${2:-} == --sources ]]; then
    printf '%s\n' "$sources/src"
    exit 0
fi
patches=("$here/wtime.patch")
stage_sources() {
    # Never patch the shared checkout further. The compiler, the portable
    # image linker and the native CLI emitter use private copies of wtime.
    mkdir "$1"
    cp -R "$sources/." "$1"
    local file
    for file in "${patches[@]}"; do
        patch -s -d "$1" -p1 --fuzz=0 <"$file" >&2
    done
}
# Pen's own tools link the machine-code backends with a bridge that lets
# Windows and macOS hosts serve the process imports and system requests.
bridge="$here/platform/wtime-bridge.patch"
portable="$here/platform/portable"
stage_tools() {
    stage_sources "$1"
    patch -s -d "$1" -p1 --fuzz=0 <"$bridge" >&2
    cp "$portable"/{image,library,emit}.goose "$portable"/{library.c,memory.h,process.S} "$1/src/"
}
if [[ ${2:-} == --stage ]]; then
    stage_tools "${3:?missing private staging directory}"
    exit 0
fi
key=$({
    printf '%s\n' "$backend"
    sha256sum <"$goosew"
    sha256sum <"$here/wtime.sh"
    for file in "$returns" "${patches[@]}"; do sha256sum <"$file"; done
} | sha256sum)
dest="$root/wtime-$rev-${key%% *}"
if [[ ! -x $dest/wtime-aot || ! -x $dest/wtime-aot.elf ]]; then
    echo "pen-goose: bootstrapping wtime at $rev" >&2
    stage_sources "$tmp/src"
    # Reuse wtime's staging of embedded number and process support. The
    # native bootstrap only compiles wtime-aot.wasm, never Pen or a guest.
    (
        cd "$tmp/src/scripts"
        python3 -B - "$goosew" "$tmp/bootstrap.c" <<'PYTHON'
import build, sys
build.build_goose(sys.argv[1], "src/wtime_aot.goose", [
    "--target", "c", "-O0", "--stack-reserve", "32G", "-o", sys.argv[2],
])
PYTHON
    ) >&2
    cc -O0 "$tmp/bootstrap.c" -lm -pthread -o "$tmp/bootstrap" >&2
    python3 -B "$tmp/src/scripts/build.py" --target wtime-aot --backend "$backend" \
        --goosew "$goosew" --wtime-aot "$tmp/bootstrap" >&2
    mkdir -p "$dest"
    # The x64 build emits a parallel compiler alongside its bootstrap.
    # Publish just the selected binary so the guest cache hashes what runs.
    compiler="$tmp/src/build/wtime-aot"
    if [[ -x $compiler.host.elf ]]; then
        mv "$compiler.host.elf" "$dest/wtime-aot.elf"
    else
        mv "$compiler.elf" "$dest/wtime-aot.elf"
    fi
    mv "$compiler" "$dest/wtime-aot"
fi
if [[ ${2:-} != --image ]]; then
    printf '%s\n' "$dest/wtime-aot"
    exit 0
fi
# Compile the portable image linker with the compiler it wraps.
linker=$dest/pen-image-$(cat "$bridge" "$portable"/{image,library}.goose "$portable"/{library.c,memory.h,process.S} | sha256sum | cut -c1-16)
if [[ ! -x $linker ]]; then
    stage_tools "$tmp/image"
    "$goosew" "$tmp/image/src/image.goose" --target wasm-direct --wasm-bundled-host --wasm-memory64 \
        --wasm-max-pages 4718592 --wasm-fixed-regions -O2 -o "$tmp/image.wasm" >&2
    # It also ships as the guest compiler, so do not require this machine's CPU.
    target=()
    if [[ $backend == x64 ]]; then target=(--target-cpu x86-64-v2); fi
    "$dest/wtime-aot" "$tmp/image.wasm" --backend "$backend" "${target[@]}" -o "$tmp/pen-image" >&2
    mv "$tmp/pen-image" "$linker"
fi
printf '%s\n' "$linker"
