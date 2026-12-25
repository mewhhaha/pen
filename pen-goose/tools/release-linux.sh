#!/usr/bin/env bash
# Package the Linux CLI, its matching player and the browser players.
# Pass the plugin, a Squid checkout for the smoke test and an output directory.
set -euo pipefail
plugin=$(realpath "${1:?expected a Squid Wasm plugin}")
squid=$(realpath "${2:?expected a Squid checkout}")
mkdir -p "${3:?expected an output directory}"
dest=$(realpath "$3")
cd "$(dirname "$0")/../.."
tests="$PWD/pen-goose/tests"
out=pen-goose/out
reported=$("$out/pen" --version)
[[ $reported =~ ^pen-goose\ ([0-9]+\.[0-9]+\.[0-9]+)\ \(Goose\ \+\ wtime-aot\)$ ]] || {
    echo "Unexpected CLI version: $reported" >&2
    exit 1
}
version=${BASH_REMATCH[1]}
if [[ -n ${RELEASE_TAG:-} && $RELEASE_TAG != "v$version" ]]; then
    echo "$RELEASE_TAG does not match $reported" >&2
    exit 1
fi

work=$(mktemp -d "${TMPDIR:-/var/tmp}/pen-release.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
bundle=$work/bundle
mkdir -p "$bundle"/{plugins,browser}
# out/ also contains build caches, generated C and links into toolchain/.
# Only ship runtime files. Keep each compiler beside its own ELF.
install -m755 "$out"/{pen,pen-bin,play,player-bin,test-aot,pen-guest,pen-window,pen-window-gpu,pen-gpu,pen-socket,pen-access,pen-audio} "$bundle/"
install -m644 "$out"/{access,aot,dev,kernel,link,mods,movie,test-module}.sh "$bundle/"
install -m644 "$out"/{libpen-aot-callback.so,libpen-gpu-callbacks.so,libwgpu_native.so,LICENSE.WGPU} "$bundle/"
compiler=$(realpath "$out/test-compiler")
mkdir "$bundle/test-compiler.d"
install -m755 "$compiler" "$compiler.elf" "$bundle/test-compiler.d/"
ln -s test-compiler.d/wtime-aot "$bundle/test-compiler"
install -m755 "$(realpath "$out/guest-compiler")" "$bundle/guest-compiler"
install -m644 pen-goose/tools/{guest,native_c,portable,player_access,player_gpu,player_libs,webgpu_abi}.py "$bundle/"
install -m644 "$out"/browser/{LICENSE,index.html,*.js,player.wasm,player_2d.wasm,player_compact.wasm,pen_web_bg.wasm} "$bundle/browser/"
install -m644 "$plugin" "$bundle/plugins/squid.wasm"
install -m644 LICENSE THIRD_PARTY_NOTICES.md pen-goose/LICENSE-* "$bundle/"
git rev-parse HEAD > "$bundle/source-commit"

archive="pen-tools-$version-ubuntu-24.04-x86_64.tar.gz"
tar -C "$bundle" -czf "$work/$archive" .
cd "$work"
sha256sum "$archive" > "$archive.sha256"
mkdir extracted home
tar -C extracted -xzf "$archive"
# Exercise the extracted tree without the build's cache, compiler or plugin overrides.
unset PEN_PLUGINS PEN_SQUID PEN_WEB_HOST PEN_WEB_COMPACT_HOST WTIME_AOT_BIN GOOSEW_BIN
unset XDG_CACHE_HOME XDG_DATA_HOME
export HOME="$work/home" PEN_STEAM=0
pen="$work/extracted/pen"
[[ $("$pen" --version) == "$reported" ]]
# Confirm both shipped interpreters can reach the advertised guest limit.
PYTHONPATH="$tests" python3 - <<'PYTHON'
from pathlib import Path
from test_pen_goose import check_guest_memory

bundle = Path.cwd() / "extracted"
check_guest_memory(Path.cwd(), bundle / "pen-bin", bundle / "player-bin")
PYTHON
"$pen" new demo --squid "$squid"
"$pen" codegen --project demo --check
"$pen" check --project demo
"$pen" test-squid --project demo
# Check that the shipped plugin and pinned compiler can run pure sparks
# on the Goose host without a squid:par.dispatch import.
python3 - <<'PYTHON'
import json
from pathlib import Path

path = Path("demo/pen.json")
config = json.loads(path.read_text())
config["compiler"]["settings"]["parallelDispatch"] = False
path.write_text(json.dumps(config))
PYTHON
cat >> demo/tests/game.sq <<'SQUID'

func square (x: U32) : U32 => return x * x

io const test_local_sparks = func () =>
  use a <~ square 3
  use b <~ square 4
  return check.report #[check.holds (a + b == 25)]
SQUID
"$pen" test-squid --project demo --aot 2>&1 | tee guest.log
grep -q 'PASS test_local_sparks' guest.log
"$pen" build --project demo --desktop --gpu --network --aot --out demo/dist/native
./demo/dist/native/play --headless --frames 2 --data "$work/save"
# Players for other systems are built from source, but this archive
# compiles their guests, from the module that wasm-opt has optimized.
mkdir guests
cp demo/dist/native/game/game.wasm guests/
for platform in windows macos-x64 macos-arm64; do
    (cd guests && python3 ../extracted/guest.py "$platform" ../extracted/guest-compiler)
done
test -s guests/guest.dll
test -s guests/libguest.dylib
"$pen" build --project demo --web --out demo/dist/site
cmp extracted/LICENSE-RayDenoiser demo/dist/native/LICENSE-RayDenoiser
test -s demo/dist/site/index.html
test -s demo/dist/site/player.wasm
mv "$archive" "$archive.sha256" "$dest/"
