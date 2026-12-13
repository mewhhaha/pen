#!/usr/bin/env bash
# Build the Goose guest runtime and the native Pen platform that drives it.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
cd "$here/.."
bash "$here/build.sh" --session
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target}"
mkdir -p "$CARGO_TARGET_DIR"
CARGO_TARGET_DIR="$(cd "$CARGO_TARGET_DIR" && pwd)"
cargo build --locked --release -p pen "$@"
(cd plugins && cargo build --locked --release --target wasm32-wasip2)
mkdir -p "$CARGO_TARGET_DIR/release/plugins"
cp "$CARGO_TARGET_DIR/wasm32-wasip2/release/pen_plugin_squid.wasm" "$CARGO_TARGET_DIR/release/plugins/squid.wasm"
ln -sfn "$CARGO_TARGET_DIR/release/pen" "$here/out/pen-host"
cat > "$here/out/pen-platform" <<'LAUNCH'
#!/usr/bin/env bash
set -euo pipefail
dir="$(cd "$(dirname "$0")" && pwd)"
export PEN_GOOSE_SESSION="$dir/session-bin"
exec "$dir/pen-host" "$@"
LAUNCH
chmod +x "$here/out/pen-platform"
echo "pen-goose: built $here/out/pen-platform"
