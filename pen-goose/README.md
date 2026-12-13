# Pen in Goose (`pen-goose`)

A standalone rewrite of Pen's runtime, WebAssembly guest host, Session Protocol v2 state machine, headless 2D/3D software renderer, asset/glTF/recording/codegen toolchain, and CLI in plain upstream [Goose](https://github.com/aardappel/goose), compiled with **`goosew`** ([`mewhhaha/goose-to-wasm`](https://github.com/mewhhaha/goose-to-wasm)) and **`wtime-aot`** ([`mewhhaha/wtime`](https://github.com/mewhhaha/wtime)) — zero Clang, zero LLVM, zero Rust runtime, and zero `libc` dependencies.

## Compilation pipeline

```text
pen-goose/src/*.goose
  ──(goosew --target wasm-direct --wasm-bundled-host --wasm-memory64 -O2)──▶ pen-goose/out/pen.wasm
  ──(wtime-aot --backend x64|aarch64)───────────────────────────────────────▶ pen-goose/out/pen-bin (static ELF)
```

Build with:

```sh
bash pen-goose/build.sh              # optimized (-O2) Direct Wasm64 + wtime-aot native ELF
bash pen-goose/build.sh --baseline   # fast cold x64 baseline AOT build
bash pen-goose/build.sh --check      # type- and lifetime-check only
```

`build.sh` resolves `goosew` and `wtime-aot` from `$GOOSEW_BIN` / `$WTIME_AOT_BIN`, sibling checkouts (`../goose-to-wasm`, `../wtime`), `PATH`, or fetches pinned releases into `pen-goose/toolchain/`.

It produces:
- `pen-goose/out/pen.wasm` — portable Direct Wasm64 module
- `pen-goose/out/pen-bin` — statically linked, zero-`libc` Linux ELF executable (directly invocable with `wtime-aot`'s `--allow-files DIR` sandboxing)
- `pen-goose/out/pen` — convenience wrapper passing `--allow-files / --allow-env '*' -- "$@"`

## Running Goose sessions on the Pen platform

The optional platform build runs the same Goose VM and session logic with Pen’s existing desktop and web hosts. Use the repository Rust toolchain, the native Pen build dependencies and the `wasm32-wasip2` target for the Squid plugin. From the repository root, with a built game bundle at `$GAME`, run

```sh
just pen-goose-platform
pen-goose/out/pen-platform --game "$GAME" --headless --script 'wait=4 shot=frame' --shots /var/tmp/pen-shots
pen-goose/out/pen-platform build --game "$GAME" --out dist/linux
sh crates/pen-web/build.sh "$PWD/pen-goose/out/web"
export PEN_WEB_HOST="$PWD/pen-goose/out/web"
pen-goose/out/pen-platform build --web --game "$GAME" --out dist/web
python3 pen-goose/tests/test_platform.py --gpu --web
```

Omit `--gpu` on machines without a graphics adapter and `--web` to skip site generation. Run the existing browser tests with `PEN_EXPECT_GOOSE=1` to require the exported interpreter. For example, with Playwright and Chromium installed, use `PEN_WEB_SITE=dist/web PEN_EXPECT_GOOSE=1 node crates/pen-web/tests/export.mjs`. For packet checks serve the site over localhost, set `PEN_CONFORMANCE_URL` to its `/qualification.html` URL and `PEN_PACKETS` to a matching native packet dump, then run `PEN_EXPECT_GOOSE=1 node crates/pen-web/tests/conformance.mjs`.

The launcher selects the AOT session worker through `PEN_GOOSE_SESSION`. The platform validates each game and starts one worker with a cleared environment and no filesystem grants. A length-prefixed copy of the Wasm is followed by numeric Session Protocol 2 requests. Responses include guest memory usage. Linux packages ship the worker beside the executable and pair the original Wasm with the native metadata. A missing worker is an error. By default the package uses the current development executable, which includes the compiler. Browser exports instantiate the same `session.wasm` via `web/guest.mjs` and need WebAssembly memory64.

This path adds process and packet-copy costs on Linux. Browser execution runs on the page thread. Rust still provides the platform services, rendering, audio, compiler integration, packaging and isolated kernel scheduling. Native system tracing is unavailable in Goose sessions. The standalone build is independent of these components.

## Regenerating the Goose protocol

Run `just sync-protocol goose` after a change to `protocol/schema.json`. It builds the Goose generator independently of the host, so it works even when `src/packets.goose` is missing. To check the committed constants without writing them, run `pen-goose/out/pen codegen --out pen-goose/src/packets.goose --check` from the repository root. The default `just sync-protocol` continues to run the Rust and Squid generator.

## Architecture (`pen-goose/src/`)

| Module | Responsibility |
| --- | --- |
| `main.goose` | CLI parser and command dispatcher (`--game`, `run`, `bench`, `packets`, `inspect`, `test-guest`, `test`, `diverge`, `new`, `check`, `gltf`, `codegen`) |
| `wasm_dec.goose` | WebAssembly binary decoder and bytecode compiler (Core 1.0, sign-ext, sat-trunc, bulk memory, multi-value, reference types/`externref`, tail calls, SIMD128) + `squid:abi`, `squid:tests`, `squid:traps`, `squid:kernels`, and `name` custom sections |
| `wasm_vm.goose` | Resumable stack-based Wasm bytecode VM with linear memory, multi-table support, SIMD128 execution, and `squid:traps` site reporting |
| `guest.goose` | Session Protocol v2 host over both `pen:guest/1` and Squid ABI 8 (`squid:host/1::call_array_f32_array_f32`), `--mod` host (`frame(ptr) -> ptr`), `GDEVSAVE` snapshot codec, and `squid:tests` runner |
| `services.goose` | Live platform queries, action bindings and capture, preferences, locale tables, captions and recorded answers |
| `saves.goose` | Version 2 player saves, scene files, lineage and five rotating backups |
| `settings.goose` | Game and engine preferences, persisted action mappings and environment overrides |
| `noise.goose` | Seeded simplex noise for point samples and heightfields with fBm or ridged octaves |
| `kernels.goose` | One isolated interpreter for synchronous Squid kernel batches, context upload, hash verification, caching and live capability events |
| `packets.goose` and `protocol.goose` | Generated `protocol/schema.json` constants, key codes, input frame encoder, 266-lane render packet decoder/validator, `service::KERNEL` canonicalization, and canonical FNV-1a hash |
| `render.goose` & `png.goose` | Headless 2D SDF rounded-sprite renderer (`fill.wgsl` parity), Z-buffered 3D mesh rasterizer (draws, retained instances, insets, sky/clear, directional & ambient lighting), and pure-Goose PNG encoder/decoder/pixel-diff |
| `assets.goose` & `gltf.goose` | `catalog.json` loader, lazy zero-DOM streaming mesh JSON loader, material loader, checkout linter (`pen check`), and glTF 2.0 / GLB importer (`pen gltf`) |
| `devices.goose` | Scripted gamepad buttons and sticks, radial dead zones, touch slots, pointer emulation, pan and pinch |
| `script.goose` & `recording.goose` | Scripted input parser/stepper (`wait`, `key`, `down`, `up`, `type`, `compose`, `commit`, `motion`, `pad`, `touch`, `lift`, `move`, `glide`, `click`, `drag`, `wheel`, `shot`, `save`, `load`, `rewind`, `pause`, `resume`, `tune`, `console`, `ui`, `game`, `quit`), `.penrec` v1 binary recording codec, and rewind timeline |
| `codegen.goose` | Protocol code generator reading `protocol/schema.json` with `--check` freshness verification |
| `math_ext.goose` & `sha256.goose` | Pure-Goose math/3D linear algebra (zero external `libm` imports) and SHA-256 / FNV-1a hashing |

## Verified results

Install Node.js 24 for the session transport test, WABT (`wat2wasm`) for the service fixture and the Rust `wasm32-unknown-unknown` target for the example guest. Run the end-to-end suite with `just test-pen-goose` or run the standalone checks alone after building with

```sh
python3 pen-goose/tests/test_pen_goose.py
```

The Linux x86-64 suite checks two 40-frame scripted input digests from Rust Pen, including queued releases, Unicode text, pointer interpolation, gamepad disconnects and multi-touch gestures. When Rust Pen is available, the suite also compares 20 example input and output packets and the final snapshot. Other checks cover service answers, noise, kernel contexts, guest tests, mods, visual scenarios, recording and replay across rewinds and loads, glTF import and generated constants.

To compare built games, pass one or both checkout paths. The test copies each guest and its assets into a temporary bundle, prints the executable and guest hashes, then checks every input and output file and the final snapshot. The tested revisions in [CONTINUE.md](../CONTINUE.md#goose-host-on-pr-5) matched all 120 scripted Gdev frames and 10 Wchair frames.

```sh
python3 pen-goose/tests/compare_games.py --rust-pen ~/.local/bin/pen --gdev ../gdev --wchair ../wchair
```

## Saves and scenes

A live session resumes a compatible `quicksave.bin` from the data directory. Otherwise it starts a new world and prefers the player's `main.scene` over the bundled scene. Game-requested writes use stamped GDEVSAVE v2, retain up to eight ancestor identifiers and rotate five copies in `backups/`. Scripted `save=FILE` snapshots remain v1. Both formats work with `inspect` and `load=FILE`. The standalone host preserves an unrecognized local version before replacing it. The native platform also diagnoses cloud conflicts at startup.

Accepted scene and save loads are embedded in recordings. Playback reads the recorded state and leaves the player's saves untouched.

## Bug reports and paused stepping

A script can use `pause step=3 report=trace.penbug resume` to capture a precise boundary. A bare `report` uses the reports directory under `--data DIR` or the platform data directory. Each ustar file contains a session summary, renderer diagnostics, a quicksave and input since the checkpoint at or before the last 30 seconds. The headless host records its own diagnostics and leaves report retention to the caller.

Use `pen report trace.penbug --out unpacked` to inspect and extract it, or `pen run GAME --replay trace.penbug` to play its recording directly.

## Standalone live services

`run` queues service replies for the next live frame. Recordings include the replies and omit kernel capability announcements. Replays use recorded input. `packets` keeps the Rust packet dumper’s deterministic input without live services. Set `PEN_KERNELS=0` to disable the isolated worker, `PEN_SERVICES_LOG=1` to log requests, or `PEN_LOCALE` to select a translation beside the game’s `text.json`.

A live game validates its startup frame before recording the initial state, including the first scene for games with an editor. The first recorded input carries preferences and asset changes. The standalone host reports the catalog and its shader and texture dependencies together. A streaming platform can deliver them over multiple frames.

Use `--data DIR` to choose where `preferences.json`, `engine-preferences.json`, `bindings.json` and reports are kept. The Linux default is the game directory under `$XDG_DATA_HOME` or `~/.local/share`. Loading a recording leaves settings untouched. Action remaps follow names when a game reorders them. The host reads `PEN_TEXT_SCALE`, `PEN_REDUCED_MOTION` and `PEN_COLOR_FILTER`. For example, `PEN_COLOR_FILTER=deuteranopia:0.5` applies a half-strength correction to software captures and `PEN_COLOR_FILTER=simulate-deuteranopia` previews the deficiency.

Locale support covers a subset of plural rules and lacks bidirectional text shaping. Steam, clipboard, URL and reporting requests return unavailable. Process manifests can be inspected. Parallel worker scheduling and process execution remain open.

## Scope & boundaries

`pen-goose` targets headless execution, verification, packet/replay determinism, asset tooling, and software-rendered PNG captures as a self-contained static ELF with zero external libraries. Interactive desktop windowing (`winit`), hardware GPU rendering (`wgpu` / Vulkan / Metal / DX12), live audio output (`cpal`), Steam SDK, and the browser host (`pen-web`) remain in the Rust workspace crates.
