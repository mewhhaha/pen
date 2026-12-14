#!/usr/bin/env bash
# Build the Goose compiler from mewhhaha/wtime's rewrite/goose branch.
# Only this bootstrap step consumes a previous release of wtime-aot.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
rev=288d45d346efbe9319d7d0cead7453b3452d1d8c
goosew=$(realpath "$1")
root="$here/toolchain"
mkdir -p "$root"
case $(uname -sm) in
  'Linux x86_64') target=x86_64-unknown-linux-gnu; digest=085de9038736631d64c9b58b6f9d6cec562a97a117105e2a29dfbc0181784232 ;;
  'Linux aarch64') target=aarch64-unknown-linux-gnu; digest=b52d6f0c3579ca5ebba15061ed720cc3617989af833c416553c99d420fcd3c77 ;;
  *) echo "pen-goose: building wtime requires a Linux x64 or ARM64 host" >&2; exit 1 ;;
esac
bootstrap=${WTIME_BOOTSTRAP_BIN:-"$root/bootstrap-v0.10.0-$target/wtime-aot"}
# Serialize first use across the CLI, player and protocol generator builds.
exec 9>"$root/wtime.lock"
flock 9
tmp=$(mktemp -d "$root/.wtime-XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
if [[ ! -x $bootstrap && -z ${WTIME_BOOTSTRAP_BIN:-} ]]; then
    url=https://github.com/mewhhaha/wtime/releases/download/v0.10.0
    curl -fsSL --retry 3 "$url/wtime-aot-v0.10.0-$target.tar.gz" -o "$tmp/bootstrap.tar.gz"
    echo "$digest  $tmp/bootstrap.tar.gz" | sha256sum --check --quiet >&2
    tar -xzf "$tmp/bootstrap.tar.gz" -C "$tmp" wtime-aot
    install -D -m 755 "$tmp/wtime-aot" "$bootstrap"
fi
bootstrap=$(realpath "$bootstrap")
key=$({ sha256sum <"$goosew"; sha256sum <"$bootstrap"; sha256sum <"$here/wtime.patch"; } | sha256sum)
dest="$root/wtime-$rev-${key%% *}"
if [[ ! -x $dest/wtime-aot || ! -x $dest/wtime-aot.elf ]]; then
    echo "pen-goose: bootstrapping wtime rewrite/goose at $rev" >&2
    # Export only committed files, even when the sibling tree has local edits.
    source_dir=${WTIME_REPO:-"$HOME/src/wtime"}
    if ! git -C "$source_dir" cat-file -e "$rev^{commit}" 2>/dev/null; then
        source_dir="$tmp/repo"
        git init -q "$source_dir"
        git -C "$source_dir" fetch -q --depth=1 https://github.com/mewhhaha/wtime.git "$rev" >&2
    fi
    mkdir "$tmp/src"
    git -C "$source_dir" archive "$rev" src scripts/build.py scripts/wtime-aot.sh | tar xf - -C "$tmp/src"
    patch -s -d "$tmp/src" -p1 --fuzz=0 <"$here/wtime.patch" >&2
    python3 -B "$tmp/src/scripts/build.py" --target wtime-aot --goosew "$goosew" --wtime-aot "$bootstrap" >&2
    mkdir -p "$dest"
    mv "$tmp/src/build/wtime-aot.elf" "$tmp/src/build/wtime-aot" "$dest/"
fi
printf '%s\n' "$dest/wtime-aot"
