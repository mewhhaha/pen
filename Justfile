gdev := "../gdev"
pen := "pen-goose/out/pen"

default:
  @just --list

# Build the native CLI, player and optional devices.
pen-goose *args:
  bash pen-goose/build.sh {{args}}

build:
  bash pen-goose/build.sh --desktop --guest-aot --gpu --http
  bash pen-goose/build.sh --web

check:
  bash pen-goose/build.sh --check

sync-protocol target="goose":
  test "{{target}}" = goose
  bash pen-goose/build.sh --sync-protocol

test-pen-goose: build
  bash pen-goose/build.sh --session
  python3 pen-goose/tests/test_pen_goose.py --sessions

test-pen-goose-aarch64: pen-goose
  bash pen-goose/build.sh --aarch64
  python3 pen-goose/tests/test_aarch64.py

test: test-pen-goose
  {{pen}} codegen --schema protocol/schema.json --out pen-goose/src/packets.goose --check
  {{pen}} codegen --project examples/bounce --check
  {{pen}} test-squid --aot --project examples/bounce

# Keep the whole runtime together, including the compiler and launch helpers.
install: build
  bash pen-goose/tools/release-linux.sh ../squid-lang dist
  mkdir -p ~/.local/lib/pen-goose ~/.local/bin
  tar -xzf "dist/pen-tools-$({{pen}} --version | cut -d' ' -f2)-ubuntu-24.04-x86_64.tar.gz" -C ~/.local/lib/pen-goose
  ln -sfn ~/.local/lib/pen-goose/pen ~/.local/bin/pen

dev *args:
  {{pen}} dev --project {{gdev}} {{args}}

squid-tests *args:
  {{pen}} test-squid --project {{gdev}} {{args}}

bench *args:
  {{pen}} bench --project {{gdev}} {{args}}

export:
  {{pen}} export --project {{gdev}} --out dist/game

packets: export
  {{pen}} packets dist/packets --game dist/game

package:
  {{pen}} build --project {{gdev}} --desktop --gpu --network --aot --out dist/package

web:
  {{pen}} build --project {{gdev}} --web --out dist/web

examples:
  python3 examples/gather/build.py dist/gather
  {{pen}} run --headless --game dist/gather --frames 10
  {{pen}} test-squid --project examples/bounce --aot

docs:
  mdbook build docs
