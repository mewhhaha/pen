# Pen in Goose (`pen-goose`)

A standalone rewrite of Pen's runtime, WebAssembly guest host, Session Protocol v2 state machine, headless 2D/3D software renderer, asset/glTF/recording/codegen toolchain, and CLI in plain upstream [Goose](https://github.com/aardappel/goose), compiled with **`goosew`** ([`mewhhaha/goose-to-wasm`](https://github.com/mewhhaha/goose-to-wasm)) and **`wtime-aot`** ([`mewhhaha/wtime`](https://github.com/mewhhaha/wtime)). The Linux CLI and player are static ELF executables. The CLI and player also build for Windows and macOS. The optional desktop device and web host use the platform dependencies below.

## Linux tools archive

Extract the entire `pen-tools-VERSION-ubuntu-24.04-x86_64.tar.gz` archive
and add its directory to `PATH`. Keep the launcher, CLI, player, helpers,
compiler directories, `browser/` and `plugins/` together. The archive
includes the Squid Wasm plugin. For Squid source projects, also provide
a [compatible Squid checkout](#language-plugins). A prebuilt game needs
no language compiler.

The [Linux release workflow](../.github/workflows/release-tools.yml)
tests the extracted archive on packaging changes. It creates a new
Squid game, checks bindings, runs the guest tests and builds native and
web exports. Only a matching version tag or a manual run for that tag
can publish the tested archive and its SHA-256 checksum. The version
comes from [the Goose CLI](src/version.goose).

## Compilation pipeline

```text
pen-goose/src/*.goose
  ──(goosew --target wasm-direct --wasm-bundled-host --wasm-memory64 -O2)──▶ pen-goose/out/pen.wasm
  ──(wtime-aot --backend x64)───────────────────────────────────────────────▶ pen-goose/out/pen-bin (static ELF)
```

Build with:

```sh
bash pen-goose/build.sh              # optimized Direct Wasm64 + Goose wtime-aot native ELF
bash pen-goose/build.sh --baseline   # fast cold x64 baseline AOT build
bash pen-goose/build.sh --check      # type- and lifetime-check only
```

The native build uses [wtime v0.18.53](https://github.com/mewhhaha/wtime/tree/8a77eb8a04edd7ce33e3fd877a0ba1c3fc9b2710). The Goose `wtime-aot` compiles Pen, the session worker, the player and AOT guests. On the first build, `goosew` emits C for a temporary bootstrap compiler from the pinned Goose sources. The host C compiler builds that tool, which compiles `wtime-aot.wasm` from the same sources. Pen caches the resulting self-hosted compiler and launcher under `pen-goose/toolchain/`. No previous wtime installation or Rust toolchain is required. The CLI also imports the core Wasm runtime from this revision. A CLI type check needs those sources and `goosew`, and skips the compiler bootstrap. Web builds only need `goosew`.

Install Git, curl, tar, patch, flock, Python 3.10+ and a C compiler (`cc`) for the native build. `build.sh` finds `goosew` via `GOOSEW_BIN`, a sibling checkout, the toolchain directory or `PATH`, or downloads v2026.6-25. To build offline with a local `goosew`, set `WTIME_REPO` to a Git repository containing the pinned revision (default `~/src/wtime`). The build caches the committed sources and applies build patches in a temporary directory, leaving local changes untouched. If the commit is missing, it fetches that exact revision from GitHub.

Two source rules keep goosew's Direct Wasm output fast. Both are properties
of the whole program, so one function can slow down every other:

- Return an owned array through one named local (`let out = str(a,b); return
  out;`), never as a constructed value, a call or a conditional. Otherwise
  every memory access searches a list of tracked array headers. The CLI
  doubles in size and the interpreter runs at half speed.
- Do not use `return` inside a closure block or `return .. from`. Set a flag
  and check it after the call.

`src/json_parse.goose` replaces `json::parse` for the first reason. The size
budget for `out/pen-bin` in CI catches a violation of the first rule.

`tools/native_c.py` translates the native devices to C. It opens their
libraries on first use, since goosew otherwise requires every named library
and symbol, including Steam and optional wgpu extensions, at startup.

[The build patch](wtime.patch) supplies bounded file reads and path resolution for the bundled host. The upstream x64 compiler now supplies sparse memory mappings and reserves 256 GiB of virtual address space for its own allocations. On x64 the build installs the parallel compiler as `wtime-aot.elf`. The launcher and this executable both contribute to the guest cache key. The game’s memory limits stay unchanged.

The native CLI and player reserve 288 GiB of **virtual address space**.
Goose partitions this range between allocation regions, including the
interpreter's linear memory. Only touched pages need physical backing.
The same build patch lets bounded AArch64 programs request the x64 range.
A guest still gets at most 4,096 ordinary Wasm pages (256 MiB).

The Linux development launcher grants the CLI access to the filesystem
root. It accepts absolute asset links and paths such as `../game/assets`.
The packaged launcher keeps its directory grants. To test a scoped run
directly, use `pen-bin --allow-files DIR -- --game DIR --headless --frames 1`.
Include the game's data directory in the grants when it is outside DIR.

The default build targets the Linux host. The full device suite is tested on x86-64. AArch64 tests use QEMU user emulation.

It produces:
- `pen-goose/out/pen.wasm` — portable Direct Wasm64 module
- `pen-goose/out/pen-bin` — statically linked, zero-`libc` Linux ELF executable (directly invocable with `wtime-aot`'s `--allow-files DIR` sandboxing)
- `pen-goose/out/pen` — convenience wrapper passing `--allow-files / --allow-env '*' -- "$@"`

## Linux AArch64

On Linux x86-64, build both targets to package a game for ARM. The basic package needs no C cross compiler. For native devices, set `AARCH64_CC` or install Zig or `aarch64-linux-gnu-gcc`.

```sh
just pen-goose
just pen-goose --aarch64
pen-goose/out/pen build --target aarch64-unknown-linux-musl --game GAME --out arm.tar
```

Both Linux target names select the player under `out/aarch64`. The basic package uses the Goose interpreter and runs headlessly. After extraction, run `./play`.

For glibc targets you can add devices. This example includes all of them. The builder compiles the guest for ARM using the local wtime-aot. The target needs no compiler.

```sh
just pen-goose --desktop --gpu --http --guest-aot
just pen-goose --aarch64 --desktop --gpu --http --guest-aot
pen-goose/out/pen build --target aarch64-unknown-linux-gnu --desktop --gpu --network --aot --game GAME --out arm.tar
```

Omit `--aot` to interpret the guest. Use `--network` when building the player and the game to ship the socket device. The Linux build flag `--http` also enables it. The desktop uses SDL2 and can use libopusfile for sound and libdbus for accessibility. Use `./play --gpu` with a Vulkan driver, or `./play --headless --gpu` for offscreen rendering. Zig targets glibc 2.28 for devices. If you supply `--runtime`, keep the matching devices beside `player-bin`. The packager checks the target, device roles and source fingerprints before publication.

Both Linux targets use the standard Goose directory listing and atomic write imports.
The CLI and player default to `goosew -O2`. For a shipping build, put Binaryen's `wasm-opt`
on the build machine's `PATH` (tested with version 133). The player then gets
duplicate function removal, dead code removal and local instruction
simplification before native compilation. An explicit `--O0`, `--O1`
or `--O2` selects that Goose optimization level and skips the extra passes.
These settings are separate from optimization of a game's Wasm at export.

Run `just test-pen-goose-aarch64` with QEMU user emulation and Python 3.12+ on Linux x86-64. Set `QEMU_AARCH64` for a custom emulator path.

After both full builds, set `QEMU_LD_PREFIX` to an ARM64 glibc sysroot with the device dependencies. Use `QEMU_SET_ENV` for any target library search paths. The optional checks use dummy SDL drivers and a private accessibility bus. The GPU check also needs an ARM64 Vulkan driver. We used Mesa lavapipe with `VK_DRIVER_FILES=/usr/share/vulkan/icd.d/lvp_icd.aarch64.json` in a Debian 12 sysroot.

```sh
python3 pen-goose/tests/test_aarch64.py --desktop --gpu --aot
python3 pen-goose/tests/test_atspi.py --aarch64
```

## Windows and macOS

### Develop on Windows or macOS

Add `--cli` to a target build on Linux x86-64 to include the development tools and a matching player. For example, to prepare a Windows development kit with local guest compilation, desktop devices and networking, run

```sh
bash pen-goose/build.sh --windows --cli --desktop --gpu --guest-aot --network
```

For Apple Silicon or Intel Macs use `--macos-arm64` or `--macos-x64` in place of `--windows`. Copy the corresponding directory under `pen-goose/out/` to the target machine. Keep the executable, workers and shared libraries together. For `pen web`, build with `bash pen-goose/build.sh --web` and copy `out/browser/` beside the executable as `browser/`. Put language plugins in `plugins/` beside the executable or set `PEN_PLUGINS`. Each plugin's granted compiler must run on the target machine.

Put that directory on your path. From a project with a compiler plugin, try

```sh
pen compile --project .
pen test-guest --project . --jobs 2
pen dev --project .
pen build --game .pen/runtime --assets src/assets --out dist/local --aot
```

For `--aot` the local CLI runs `wtime-emit`, built from the same Goose wtime sources as the cross-builder. It looks for Zig on the path or in `PEN_ZIG`, then tries MinGW GCC on Windows or `cc` on macOS. Zig supports building an Intel guest when the Intel CLI runs under Rosetta. The local guest compiler targets the architecture of the running CLI. Use the Linux cross-builder for other targets. The exported game carries its own guest library and runs without a compiler.

### Export players from Linux

On Linux x86-64, build the CLI and the players you want to ship. Cross-compilation uses Zig 0.17, a host C compiler, Python 3.12+, curl and 7-Zip (`7z` or `7zz` for macOS). For example, with `GAME` set to a game directory containing `game.wasm`, run

```sh
bash pen-goose/build.sh --guest-aot
bash pen-goose/build.sh --windows --desktop --gpu --guest-aot
bash pen-goose/build.sh --macos-arm64 --desktop --gpu --guest-aot
bash pen-goose/build.sh --macos-x64 --desktop --gpu --guest-aot
pen-goose/out/pen build --game "$GAME" --desktop --gpu --aot --target x86_64-pc-windows-gnu --out dist/windows
pen-goose/out/pen build --game "$GAME" --desktop --gpu --aot --target aarch64-apple-darwin --bundle-id com.studio.game --out dist/apple
pen-goose/out/pen build --game "$GAME" --desktop --gpu --aot --target x86_64-apple-darwin --out dist/intel
```

All three targets start from Direct Wasm64 compiled by `goosew -O2`. `wtime-aot`'s x86-64 and ARM64 compilers turn the module into machine code, the same way as on Linux. [`image.goose`](platform/portable/image.goose) writes that code as one position-independent image, and [`process.S`](platform/portable/process.S) and [`process.c`](platform/portable/process.c) connect it to a native Goose host for arguments, files, clocks and device pipes. Zig compiles the host and the small device helpers, and links the executable. The x86-64 executables need an x86-64-v2 processor. The image linker is built from the pinned wtime sources with [a patch](platform/wtime-bridge.patch) that hands process imports to the host.

The CLI finds `out/windows/player.exe`, `out/macos-arm64/player` or `out/macos-x64/player` by target. Use `--runtime PATH` to supply a matching binary and its sibling libraries. Windows packages contain a game-named executable. macOS packages contain an application bundle with the game under `Contents/Resources`. The output is ready for local testing. Distribution signing and notarization are separate steps. Omit `--gpu` for SDL alone, or omit both device flags to ship a headless game. The build downloads SHA-256-checked SDL2, Ogg, Opus, opusfile and optional wgpu-native dependencies.

Launch the game from any directory. The window uses WebGPU when packaged, with an SDL software path via `--software`. Use `--headless` for a software capture or `--headless --gpu` for a WebGPU capture. Omit `--aot` to interpret guest Wasm.

With `--guest-aot`, the build also ships wtime's machine-code compilers beside the CLI. When you select `pen build --aot`, it compiles the chosen guest Wasm into `guest.dll` on Windows or `libguest.dylib` on macOS. The library is the same code as on Linux. [`library.c`](platform/portable/library.c) adapts its calling convention and memory requests. Zig is needed on the build machine to link it. The package includes a Goose worker, its exchange callback, the original guest module and its SHA-256 digest. The player verifies the module before calling the guest. Restoring a checkpoint starts a fresh worker against the same immutable library, so a failed restore leaves the previous session intact. On x64 the default guest target is `x86-64-v2`. ARM64 builds use their target defaults.

`--cpu` accepts the same x86-64 presets as on Linux, except `native`: name the processor level the players need. Unsupported Wasm features produce a build error. Leave off `--aot` for games that need the interpreter, including games that modify the primary function table.

To ship online play, add `--network` to the target build and to `pen build`. The player starts a separate Goose socket worker only when a game uses UDP, the TCP relay, a devtools connection or a WebSocket stream. A game can broadcast and use netplay together. The same packet, rollback and spectator code runs on Linux, Windows and macOS.

## Embedding the session runtime

`bash pen-goose/build.sh --session` builds an independent Goose session as both a native executable and a Wasm64 module. The native worker reads length-prefixed messages from standard input with no filesystem or environment grants. The first message contains the game Wasm. Subsequent messages carry Session Protocol 2 requests. Replies include the guest memory usage. For a memory64 browser or Node.js, copy `out/guest.mjs`, `out/session.wasm` and the adjacent `out/session-host/` directory together. The adapter uses the math and memory helpers from the same Goose compiler release to read debug information. See `tests/test_sessions.mjs` for a complete exchange including shutdown.

## Language plugins

A project can ship a prebuilt `game.wasm` without any compiler. `pen new DIR` creates game metadata and starter assets without choosing a language. To select a language plugin when creating the project, pass both `--plugin NAME` and `--entry PATH`. For example, a plugin called `sample` that accepts a source file at `src/main.demo` would use

```sh
pen-goose/out/pen new demo --plugin sample --entry src/main.demo
```

Supply the source file, the Wasm plugin and any settings it needs.

For Pen’s Squid starter, use a Squid Wasm plugin built for the same compiler as the checkout. This creates a cube game, tests, assets and generated bindings in an empty directory.

```sh
pen-goose/out/pen new demo --squid ../squid-lang
pen-goose/out/pen check --project demo
pen-goose/out/pen test-squid --project demo
pen-goose/out/pen run --project demo --headless --frames 15 --shot cube.png
```

With `new demo --plugin squid` and no entry, the CLI checks `PEN_SQUID` and then looks for `squid-lang` beside the project or its ancestors. It prefers `compiler-goose/build/squidc-goose` (`squidc-goose.exe` on Windows) and enables runtime index checks for that compiler. If only `generated/compiler/squidc.gz` is available it configures the packed compiler. For any language, the launcher can run a granted gzip-compressed compiler. Goose checks the gzip member and reuses the decompressed bytes in a private directory for that invocation.

For Squid projects that use `use … <~`, set `"parallelDispatch": false` under `compiler.settings` in `pen.json`. The plugin passes `--no-parallel-dispatch` to the project server. Pure batches and sparks then run locally without importing `squid:par.dispatch`, which the Goose host does not provide. Omitting the setting keeps the default compiler behavior. Use the compiler revision below or a newer compiler supporting that flag.

Squid revision `0aed3090` rejects Windows drive paths in its native asset reader. For that revision, apply [the compiler path fix](../plugins/squid/compiler-goose-windows.patch) in a separate Squid checkout before building the Windows compiler. From the Pen repository root, `git -C ../squid-lang apply --check "$PWD/plugins/squid/compiler-goose-windows.patch"` checks whether the patch fits. Remove `--check` to apply it. Point `plugins.squid.run.squidc` in an existing project's `pen.json` at that compiler. The Wasm plugin and Pen runtime need no changes for this fix.

Build the Squid plugin from the same Pen checkout when updating the compiler. This version emits `@panic` and `$Just` and uses owned event arrays. The starter and all three guest tests passed with [Squid 0.22.0](https://github.com/mewhhaha/squid-lang/releases/tag/v0.22.0) (revision `b0efcf61`), built with `goosew` v2026.6-21. To reproduce that pairing without modifying a sibling checkout, run these commands from Pen's repository root.

```sh
work=$(mktemp -d /var/tmp/pen-starter.XXXXXX)
mkdir "$work/squid" "$work/plugins"
git -C ../squid-lang archive b0efcf618ff3bede42566231b68c8c512d98669a | tar -xf - -C "$work/squid"
(cd "$work/squid" && sh compiler-goose/build.sh --release)
CARGO_TARGET_DIR="$work/target" just plugins
cp "$work/target/wasm32-wasip2/release/pen_plugin_squid.wasm" "$work/plugins/squid.wasm"
export PEN_PLUGINS="$work/plugins"
pen-goose/out/pen new "$work/demo" --squid "$work/squid"
pen-goose/out/pen codegen --project "$work/demo" --check
pen-goose/out/pen check --project "$work/demo"
pen-goose/out/pen test-squid --project "$work/demo"
```

Both `codegen [--check]` and `compile` look for `pen.json` in the current directory and then its parents. Use `--project DIR` to start the search elsewhere. Binding generation uses the schema embedded in the CLI unless you pass `--schema FILE`. `check` builds the configured game and optional `compiler.devtools` entries before linting. Use `--assets-only` for a check without compilation. `run`, `bench`, `packets`, `test`, `diverge`, `build` and `export` also discover the checkout when you omit the game path.

Set `plugins.NAME.wasm` to an absolute or project-relative path to pin a specific module. Otherwise the CLI searches in order for

1. `$PEN_PLUGINS/NAME.wasm`
2. `plugins/NAME.wasm` beside the executable
3. `plugins/target/wasm32-wasip2/release/pen_plugin_NAME.wasm` in a Pen development checkout, with hyphens converted to underscores
4. `DIR/plugins/NAME.wasm`

Use a plugin built for your language and library versions. For an existing checkout, run these commands from the Pen repository root or pass `--schema PATH` to codegen.

```sh
pen-goose/out/pen codegen --project "$GAME" --check
pen-goose/out/pen run --project "$GAME" --frames 10
pen-goose/out/pen build --project "$GAME" --out game.tar
```

With `--project DIR`, the commands `run`, `bench`, `packets`, `diverge`, `fuzz`, `test` and `build` compile once before using the checkout. A failed build stops the command and preserves the previous module. Use `--game DIR` or `run DIR` for prebuilt games. To compile without running, use `pen compile --project DIR`.

The CLI and packaged players on Linux, Windows and macOS accept both `--size 320x240` and `--size=320x240` for options with values. Only the first equals sign separates the option from its value, so a quoted argument such as `"--script=wait=2 shot=title"` stays intact. The launcher passes arguments following `pen tool … --` through unchanged.

In a GPU build, use `--software` with `run`, `dev`, `desktop` or the packaged `./play` to request a software WebGPU adapter such as Mesa lavapipe. This runs the WebGPU shaders, as does `PEN_SOFTWARE=1` with `--gpu`. It requires an installed software Vulkan driver.

On Linux, `pen run` opens a window when the desktop device is installed, a display is available and both input and output are terminals. Use `--headless` to force offscreen play or `--window` to open a window from a script. A failed checkout build stops before the window opens. Windowed play uses software rendering by default. Add `--gpu` with a WebGPU build, `--overlap` for pipelined presentation or `--clipboard` to enable desktop copy and paste.

`compiler.entry` selects the source entry. Existing Pen manifests that choose a plugin and omit the entry use Pen’s default `src/main.sq`. The plugin opens the compiler session, builds with an empty overlay list and closes the session. The host checks the returned module before atomically replacing `.pen/runtime/game.wasm` or the explicit `--out FILE`.

An in-VM compiler can read sources and return Wasm directly. During compilation and test discovery, `pen:plugin/files@0.4.0` exposes the checkout and any additional paths in `plugins.NAME.read`. For example, `"read": ["../shared", "/opt/library"]` grants two extra roots. The plugin uses absolute paths. The host resolves them through wtime before reading, listing sorted directory names or answering metadata queries. Use ordinary directories. The pinned runtime can refuse symbolic links.

For native compilers, Goose resolves each named `plugins.NAME.run` grant. A plugin can keep multiple programs open, each with its own standard streams, argument vector and environment. Denied grants, missing programs and writes after closing input return WIT errors to the plugin. A zero-byte read limit still allows one byte. The plugin can read the last 64 KiB of a child's diagnostics as UTF-8. Each compiler call has a deadline. The Linux launcher uses Bash, GNU coreutils and a private directory in `/var/tmp` for binary transfers and compiler diagnostics. The adapter returns short reads and supports per-read and wait timeouts. Compile only trusted checkouts.

A plugin can use `pen:plugin/guest@0.4.0#run-u32-packet` to run a Stage-0 generator. The plugin supplies a Squid ABI 8 module with no imports and an export taking and returning an array of U32. The Goose VM runs it in a fresh instance under the plugin deadline, with a 256 MiB memory limit and at most 33,554,432 words per packet. The host copies the output and returns trap locations when available. The language plugin owns the mapping from assets to generated source. The host keeps up to 64 generators in memory, with an estimated 64 MiB limit for retained source and compiled function bodies. It compares all input module bytes and reuses the most recent decoded module. Each call checks its requested export and starts with fresh memory, tables, globals and stack.

For rejected builds, the CLI shows the plugin's diagnostic codes and messages with source locations, related spans, suggestions and documentation. It uses UTF-8 byte offsets from the plugin to find the line and character column. A test overlay takes precedence over the source file. File reads use the existing plugin grants. Generated-source diagnostics can supply `virtual_source` and Stage-0 provenance in JSON details. Only the Squid profile adds default help for `.sq` files when a plugin omits it.

Use `pen compile --watch --project DIR` to keep the compiler session open and rebuild the Wasm module after edits. The plugin reports dependencies through `session.watched`. The Linux launcher uses GNU find and sha256sum to check file metadata every 200 ms, excluding `.git`, `.pen` and the output file. One quiet interval triggers the next build. If the compiled bytes are unchanged, Pen validates the module and leaves the file and live player in place. Rejected edits leave the previous module in place. Stop with Ctrl+C. Restart after manifest changes or a compiler crash.

Use `pen codegen --project DIR --rust FILE` to export the matching Rust host contract after generating the checkout’s language bindings. Add `--check` to verify both without writing. The CLI embeds the fixed `packets.rs` generated by `just sync-protocol` for its built-in schema. CI compares it to a fresh `pen-codegen` run. The shipping player excludes the Rust source. After editing the schema, regenerate the repository outputs and rebuild the CLI before exporting. Use `--schema` or `--out` separately from `--rust`.

The Goose VM calls `pen:plugin/codegen@0.4.0#generate` with the schema, the checkout’s protocol extensions and the compiler settings. The host passes compact JSON, preserving key order. Absent or null settings become `{}`. A missing protocol becomes `null`. The plugin decides what to generate and which obsolete paths to remove. The host checks the full list and copies the data before post-return. Use trusted projects and plugins. Generated outputs are checked as relative paths. Keep the output tree free of symlinks.

For a bare module, the plugin host accepts UTF-8 wasm32 reactors with wit-bindgen or Standard32 (`cm32p2`) names. For a component, Goose follows the requested public interface through its canonical lifts. A lift declares the core function, memory and optional post-return function. Each lift or lowering selects its own string encoding and allocator. UTF-8, UTF-16 and compact Latin-1/UTF-16 are supported, including surrogate pairs. The host rejects malformed strings before applying generated files. The private core export names are up to the plugin author. Ordinary imports can also use private names. Goose follows direct canonical lowerings and the fixed forwarding tables that wit-component uses when an import needs the reactor memory. The resolved methods use the same file and process grants as a bare module. A direct instance or a wit-component wrapper can supply the methods. Methods on one compiler session must share a reactor. Code generation, test discovery and each new compiler session start with private memory, globals, tables, WASI handles and child resources. The three interfaces can live in separate reactors. Only the copied test plan crosses from discovery to compilation. A watch session keeps its reactor across edits. Bare reactors can specify separate `cabi_import_realloc` and `cabi_export_realloc` functions. A wrapper can instantiate an inner component and re-export its Pen interfaces under public names. Goose follows the selected instance and its explicit import arguments through nested wrappers. Internal names can differ from public names. A wrapper can select and rename individual functions from one interface, both when passing host methods into a nested component and when exposing plugin methods. Goose resolves the original host method through each layer. Missing methods cannot fall back to a public name. Each function retains its original memory, string encoding, allocator and post-return hook. Only the methods the wrapper exposes are callable. Host grants still apply to the public import. Uninstantiated modules do not take part in selection. Standard32 components can initialize the reactor through a table fixup's imported start function. Code generators can also read files within the checkout and its configured read roots, list sorted directory entries and resolve canonical paths. Paths supplied to the file service must be absolute. A generator can use the same named helpers as the compiler. Each program must be granted by `plugins.<name>.run` in `pen.json`. The process interface supplies a per-plugin cache directory and child handles for binary pipes, stderr, waiting and termination. Plugin memory is capped at 256 MiB and the default deadline is 300 seconds. Set `PEN_TEST_COMPONENT` to the built Squid component to include it in the suite. Also set `PEN_TEST_SQUID_DIR` to a matching Squid checkout to compile a fresh project with private import names, exercise session and child handles and verify that a failing destructor prevents publication.

For components that share core objects across modules, the CLI links the declared instances in one Goose wtime store. Each module receives its explicit arguments. A synthetic instance can select and rename functions, memories, tables and globals. Aliases refer to the original object, so active data segments, start functions, indirect calls and memory growth work across modules. Each public method can select its own memory, allocator and post-return hook. An imported function can use a separate allocator for its result. Only explicit canonical lowerings and resource operations can reach the plugin host. Calling a lowered function during canonical allocation or post-return traps before publication.

When a language plugin connects sibling components, Goose wtime instantiates the selected graph as a unit for code generation, test discovery or compilation. One child can supply a typed interface to another and maintain its own state across calls. The graph can import the Pen file and process services, logging and `run-u32-packet`, WASI 0.2 clocks, timers, polling, streams and randomness. As in the reactor host, stdin is closed, stdout and stderr go to the log, and the plugin inherits no arguments, environment, terminal or preopened directories. Wrappers can rename host calls. The guest runner uses the same deadline and copies U32 packets, including values whose bit patterns represent NaNs as floats. Pen checks the `generate` signature, collects the result after canonical post-return and applies the same path, size and duplicate checks as for bare reactors. The test pairs a stateful provider with a separate generator and verifies that rejected output leaves the checkout unchanged.

A compiler session owns its component instance. Pen checks the WIT signatures of `open`, `build`, `watched` and `close` against the plugin's session resource type. A watch loop reuses that session across edits. The test runner opens a separate instance for `tests.find`, copies the plan and groups consecutive modules by entry point. The compiler builds each group using its own overlays. For a one-shot build, Pen closes and drops the session before publishing the Wasm file. A rejected build or failed destructor leaves the existing file intact.

Conventional single-reactor components with direct imports or recognized forwarding tables still use Pen’s interpreter. The shipping player does not link the plugin runtime. The host implements the Pen WIT world and its WASI imports. Arbitrary third-party interfaces require a provider inside the component.

The Goose host provides WASI Preview 2 clocks, timers, poll, randomness and standard streams to plugins. Standard input is closed. The argument list, environment and list of preopened directories are empty. A WASI library can enumerate its directories without receiving any checkout paths. Stream subscriptions must be released before their parent stream. Each complete stdout or stderr line goes to Pen’s log. The plugin timeout also bounds a wait for a timer. File and process access still use Pen’s explicit grants.

A compiler may request a WASI network handle. Both a bare reactor and
a composed plugin receive the same restricted resource. Creating a TCP
or UDP socket returns `access-denied`. Resolving any name, including
`localhost`, returns `permanent-resolver-failure`. These requests never
open an OS socket or reach a resolver.

### Checkout tools

Use `pen tool NAME -- ARGS...` to run a trusted checkout’s own command. For example, `pen tool ink --project ../ink -- pack /var/tmp/ink-dist` uses the manifest and binary selected by `tools.ink` in Ink’s `pen.json`. These external tools use Cargo with the checkout’s lockfile. They receive their original standard streams and arguments, `PEN_PROJECT` and `PEN_EXECUTABLE`. The Pen runtime and shipping players have no Cargo dependency.

### Checking assets

```sh
pen-goose/out/pen check --project "$CHECKOUT" --assets-only
pen-goose/out/pen check --game "$BUNDLE" --gpu
```

The full player and `check` share the material validator. A material needs a shader key, a four-channel color with nonzero alpha and `lit` or `unlit` lighting. Failed materials keep their catalog indices. They load no dependencies. Their mesh and sprite draws are skipped, and world tiles use a white atlas.

`check` visits every asset, including files that would be left out of a package. It checks mesh, material, image and audio formats, shader includes, catalog references, texture size and mip levels. It checks translations against the base table, including placeholders and plural forms. An existing game module counts toward asset reachability even with `--assets-only`.

On Linux, `check` uses the native Goose decoders in `pen-gpu` when the helper and CLI have matching source fingerprints. The CLI reads each mesh, GTEX image and sound recipe and sends only the bytes. These checks run on the CPU even when Vulkan is unavailable. Files over 8 MiB, empty files and installations without a matching helper use the same decoders in the CLI.

Configure `assets.lints` in `pen.json` with `maxTextureSize` (4096 pixels), `maxFileSize` (16000000 bytes), `deny` (lint names to make fatal) and `allow` (lint names mapped to lists of relative globs). The lint names are `format`, `missing`, `unused`, `oversized`, `mips` and `locale`. For example, `{"deny":["unused"],"allow":{"unused":["drafts/**"]}}` rejects unused assets outside the drafts folder.

On Linux, build with `--hdr` or `--ray-query` for full offline WGSL checks. The matching helper uses Naga in wgpu-native with all capabilities enabled. It needs no GPU. Pen expands includes, checks a shared shader once and prints diagnostics in file order. With the stock library, without a matching helper or for modules over 8 MiB, the CLI checks includes, declaration structure and simple return types. Pass `--gpu` to `check` to validate against the installed WebGPU adapter, which may have fewer capabilities.

## Live development

```sh
pen-goose/out/pen dev --project "$CHECKOUT" --headless --frames 300
pen-goose/out/pen dev --project "$CHECKOUT" --gpu --aot
```

`dev` starts the watcher and waits for the current checkout to build before starting the player. It uses the SDL2 desktop by default. Headless development runs at up to 60 ticks per second. The optional GPU and native guest flags require the corresponding build options.

A replacement starts in a separate guest instance. Pen checks the state schema, restores a snapshot and validates a zero-time frame before swapping instances. GPU builds check the new picture with temporary WebGPU resources. A compiler error, incompatible schema, refused restore, invalid frame or failed picture keeps the previous game running. Asset changes refresh the catalog, renderer, sound clips and translations independently. The player runs the guest on its own thread of execution while the language plugin compiles. Loading and validating a candidate can pause display briefly.

When the running guest sends an invalid picture, development pauses on the last good picture. Pen keeps the mutation that the guest already made. The rejected input stays out of the timeline, recording and trace. The next live tick receives a focus-loss event. Use Play to retry, or let a valid replacement resume play. A production run stops at the error and reports the failing field.

On Linux a guest can run for five seconds at a time during development and for 60 seconds during normal play. The interpreter checks elapsed time and the AOT worker arms a timer while the guest runs. Waiting for input or a paused console uses no guest time. If a development tick times out, Pen discards that instance and restores the last accepted state from a checkpoint and any subsequent accepted inputs. The watcher stays open for a corrected build. Browser execution uses the browser's Wasm engine and has no such timer.

A successful replacement keeps your position in the timeline. Rewind to play earlier input on the new build. When you restore a checkpoint from an older build, Pen discards later checkpoints and rebuilds them during replay. An explicit pause or step keeps the game paused across a reload. If recording is active, Pen starts a new recording at the restored state so every exported frame belongs to one executable. Use `run --replay` for playback. Stop development with Ctrl+C.

### Browser development

On Linux, build the local HTTP device and browser player, then start the checkout's compiler and asset watchers.

```sh
just pen-goose --http
just pen-goose --web
pen-goose/out/pen web --project "$CHECKOUT" --port 8000 --gpu
```

Open the printed loopback address and choose Play. Omit `--gpu` for the software renderer. The server serves the current Wasm, scene, assets and translations. A code edit downloads the new module. An asset edit refreshes the browser's in-memory files. The Goose session checks the candidate and restores the current state before switching. WebGPU validates new resources separately so an invalid shader leaves the previous picture running.

If the compiler plugin declares a `devtools` entry, Pen runs the console as a separate Wasm guest. You can edit it while the game runs. The browser keeps the last working console if a reload fails. WebGPU draws the overlay on a separate target and reads back a mesh preview only when requested.

During development, hold Ctrl+Shift and press P to pause or play, period to step, comma to go back one frame or R to replay the last five seconds. These controls also work without a console guest.

The developer console's `frame 1` request reports milliseconds for the previous completed game tick. Wait includes the synchronous guest exchange. Guest reports the same interval, so count it only once. The browser reports the wait for GPU completion and repaint under pacing. Canvas acquisition is separate from rendering. A paused game returns -1 for phase times until it ticks again.

With the Ink state adapter, Bake sends the snapshot's current overrides to the checkout. The console log reports the result. A second request while the first is pending returns unavailable. Browser sessions leave local preset files alone.

The development endpoint `POST /__pen/bake` accepts a JSON array of tunable ID and value pairs from the local page. Pen checks each range and replaces only the selected default numbers in `src/tunables.json`. Static exports run independently of the server.

The browser exposes the visible game interface to assistive technology. When the console declares controls, its interface takes over until it closes. The host tracks focus, modal dialogs, disabled groups, selected items and range values. A screen reader can focus or activate a control and use arrow keys to change an adjustable value. Captions appear in a polite live region when the game enables them. Game text entry continues to use the game’s focused text box.

Use `pen clean` to remove Pen's ten platform cache categories under `$XDG_CACHE_HOME/pen` or `~/.cache/pen`. This leaves other directories, per-project package stores, custom asset stores outside those categories and game data in place.

### Asset recipes

```sh
pen-goose/out/pen assets --project "$CHECKOUT" --check
pen-goose/out/pen assets --project "$CHECKOUT" --only icons --only textures
pen-goose/out/pen assets --project "$CHECKOUT" --watch
```

`assets` reads `pipeline.json`, orders the recipes by which outputs they consume and runs one at a time. With no selector it brings all steps up to date. A repeated `--only STEP` selects individual steps in dependency order. A check reports unknown builds separately and fails on stale files. A normal build can restore missing or changed outputs from the cache. Use `--cache DIR` or `PEN_ASSET_CACHE` to share a cache with Rust Pen. The default is `$XDG_CACHE_HOME/pen/assets` or `~/.cache/pen/assets`.

External recipes use `just` in the checkout. The Linux launcher uses `setsid` to stop a running recipe with the watcher. Use trusted checkouts. An `atlas` step packs PNG and JPEG sprites in Goose and writes an atlas map, one or more PNG pages and optional Squid frame constants. Configure it with `out`, `squid`, `maxSize`, `extrude`, `spacing`, `trim` and `powerOfTwo`.

`dev` starts this watcher when a checkout has a pipeline. Use `--no-pipeline` to disable it. The watcher establishes a baseline, then rebuilds when source content changes, including edits that arrive during another build. Restart the watcher to pick up a new pipeline definition.

### Guest tests

Use the project’s language plugin to discover tests, build each module with temporary source overlays and run the exports. The test build leaves the published game and source files in place. A test plugin can list and read files inside the trusted checkout during discovery.

```sh
pen-goose/out/pen test-guest --project "$GAME"
pen-goose/out/pen test-guest --project "$GAME" tests/example.sq --filter inventory --deadline 60
pen-goose/out/pen test-guest suite.wasm
```

For Squid guests, Pen checks the version, kinds, lengths and UTF-8 of
`squid:traps` when it decodes the module. A trap in the interpreter,
Linux guest worker or browser can report the guest's panic or bounds
message. The host clears a previous site ID before a fresh invocation
of a guest with a trap table. Plain `pen:guest/1` programs retain their
own memory layout.

An explicit file is resolved first from the current directory and then from the checkout root. The plugin chooses the entry, export prefix and expected result for each module using `pen:plugin/tests@0.4.0`. The runner checks compiler rejections, expected traps, Unit and Bool results and numeric check reports. Each test starts with fresh guest state. The per-test deadline defaults to 600 seconds. A timeout fails even an expected trap. The launcher runs independent modules with up to `--jobs N` workers and prints results in discovery order. The default is half the available CPUs, rounded down and limited to 1–8. Tests within a module run sequentially. The plugin builds modules through one compiler session per entry.

In a trusted checkout, a successful full guest suite also runs the Cargo manifests listed in `tests.rust` in `pen.json`. These checks receive the same filter, thread count, `PEN_TEST_DEADLINE_SECONDS`, `PEN_TEST_PROJECT` and `PEN_EXECUTABLE`. An explicit guest file skips this step. The manifests must resolve to files inside the checkout.

`test-guest` and `test-squid` use the installed Goose wtime
worker for a checkout with multiple test modules or a single module of
at least 128 KiB. This includes a single file selected on the command
line. On Linux, Windows and macOS a single large test module can
reuse the compiled library across filter changes. Each case still runs
in a fresh worker. A multi-module run leaves the temporary libraries
out of the cache. A small module runs in the interpreter by default. Standalone
Wasm files and session scenarios keep their selected backend.
Use `--aot` to require the worker or set `PEN_WTIME_AOT=0` to turn
off automatic compilation. Only run compiled guests you trust.

```sh
just pen-goose --guest-aot
pen-goose/out/pen test-guest --aot --project "$GAME"
```

The CLI discovers and validates tests, stages the modules in a private
directory under `/var/tmp` and closes the compiler plugin. Staging has a
4 GiB cumulative output budget. Each compiled test runs in a fresh
process with its own deadline. The worker uses Goose native FFI to call
the library and copies array reports before invocation cleanup.

For a single large module, wtime can reuse the compiled library under
`$XDG_CACHE_HOME/pen/wasm/test-v1` or `~/.cache/pen/wasm/test-v1`.
Reuse depends on the exact Wasm, compiler and machine features.
Multi-module runs and machines without a suitable private cache build
temporary libraries. `pen clean` removes this cache along with Pen's
other caches.

### Guest backtraces

A compiler plugin can provide standard Wasm names and an embedded
[version 3 source map](../docs/source-maps.md). The interpreter and
the browser report the innermost function first, followed by its
callers. Each position uses the original Wasm instruction offset,
a function name or index, and the source file with one-based line
and column numbers. An export name fills in for a missing function
name. A segment with only a generated offset ends a source range.

The compiled worker records locations for modules with valid embedded
maps. It can report the fault and up to 64 callers. Pen adds private
globals to the worker's compilation input. The original Wasm, linear
memory and packet layout stay unchanged. Pen reads those globals when
a call fails. It never reruns a failed tick to get a backtrace.
An existing export beginning with `pen:debug:` disables this pass.
For modules without a map, the interpreter still reports a stack
with function names or indices. To record the same locations in a
compiled worker, set `SQUID_INLINING=0` when running the game or
tests with `--aot`, or when building an AOT package. This adds
instructions to the compiled guest. The setting has no effect on a
package that is already compiled. Squid trap site messages work
independently.

The browser uses the offsets in the JavaScript engine's exception
stack. The number of frames available depends on the engine. A
shipping optimizer can inline a caller, so use `build --no-optimize`
when checking a specific stack. Pen reads embedded maps locally and
never retrieves external map URLs.

### Visual comparisons

Run `pen test` from a checkout to compile once and read `tests/visual/scenarios.json`. To test a compiled game directly, pass both the scenario file and `--game DIR`. The plugin supplies the checkout's game and Pen reads its named events. Each scenario starts from the game's initial scene with its own temporary saves. A script can take several shots.

The suite loads the compiled module and catalog once. Each case gets a fresh guest and input stream. GPU cases share resident assets and rendering history in scenario name order. For scenes with temporal effects, the first case draws the opening frame 36 times offscreen before live input. This models the native renderer’s 0.6-second fade at 60 Hz without advancing the simulation. Running one case with `--only` can change its initial lighting or antialiasing. Compare the same selection when reviewing those effects.

```json
{
  "size": [480, 320],
  "fps": 60,
  "threshold": 0.01,
  "scenarios": {
    "roll": {
      "about": "Hold right, then release",
      "script": ["shot=start", "down=ArrowRight wait=45 up=ArrowRight wait=15 shot=end"]
    }
  }
}
```

The runner compares RGB channels with the images under `golden/SCENARIO` beside the scenario file. The threshold is the root mean square error on a 0–1 scale. Use `--software` to request a fallback adapter and `software_threshold` to set its tolerance. A build without a device uses the software rasterizer. Missing or resized images, excessive error and scenarios without a shot fail the run.

Open `.pen/visual/review.html` to see the actual images, reference copies and fourfold differences. The same results are in `review.json`. Set `--out DIR` and `--golden DIR` to change those directories. Each `--only TEXT` adds a substring to the selection. Use `--update` with that selection to replace its reference images.

To accept individual images on Linux, build the local socket device with `just pen-goose --http`. Add `--gpu` to build both devices. Run `pen test --review` to serve the new results or `pen test --review --last` to regenerate the page from saved results without compiling or drawing. The printed loopback address uses a free port in 8000–8015 by default. Pass `--port N` to choose one or `--port 0` for an OS-assigned port. The Accept button copies only the selected run images into the golden directory and refreshes the adjacent previews. Stop the review with Ctrl+C.

### Session scenarios

An explicit scenario file can drive a separate game through a numeric callback. Build the WebGPU device with `just pen-goose --gpu` and run

```sh
pen-goose/out/pen test-guest --project "$GAME" --session tests/scenarios/continue.sq
```

The plugin builds the game once without overlays, then builds the selected drivers in test mode. Each matching ABI 8 export takes an Array F32 callback and returns an Array F32 report. The game can use either guest ABI. The driver receives copied arrays. Pen handles ticks, key presses, accessible names, clipped pointer clicks, snapshots, equality checks and screenshot comparisons. Each case starts with separate player data and must make at least one assertion before finishing. Cases run sequentially.

Use `--filter TEXT` to select exports and `--deadline SECONDS` to set the per-case wall-clock limit. Add `--aot` to compile the game guest. The driver runs on the interpreter. `--software` requests a fallback Vulkan adapter or uses the software rasterizer in a build without a device.

The default output under `.pen/session-tests/run-*/` includes the loose game bundle, input recording, initial and final saves, UI tree, trace, shots and failure images. Reference images live in `tests/scenarios/golden`. Select other locations with `--out DIR` and `--golden DIR`. `--update` writes new goldens. Missing or out-of-tolerance images fail an ordinary comparison.

### Compiled gameplay on Linux

Build the Linux worker with `just pen-goose --guest-aot`. Combine it with
`--desktop --gpu` for accelerated desktop rendering. With this worker
installed, `pen run`, `pen --game` and the development `pen desktop` select
Goose wtime automatically for eligible Squid ABI 8 games. The CLI inspects
the module after the language plugin finishes building it. The same bytes
are used for playback. Plain `pen:guest/1` games, live development, traced
sessions and runs without a worker use the Goose interpreter.

- Set `PEN_WTIME_AOT=0` to select the interpreter. `--no-wasm-cache` also
  disables automatic compilation.
- Set `PEN_WTIME_AOT=1` to extend automatic selection to `bench`, `packets`,
  `diverge` and `test`.
- Pass `--aot` to force the worker, including for plain games. Combining
  it with `--no-wasm-cache` requests a new compilation without storing it.
- Packaged games follow the backend chosen at build time. The receiver
  for `serve --allow-run` always uses its installed interpreter.

```sh
pen-goose/out/pen run --game "$GAME" --aot --frames 120 --record-input demo.penrec
pen-goose/out/pen packets pairs --game "$GAME" --aot --frames 120
pen-goose/out/pen diverge demo.penrec --game "$GAME" --aot
pen-goose/out/pen bench --project "$CHECKOUT" --aot --frames 600
```

The game exposes a Pen session over `pen:guest/1::exchange` or the Squid ABI 8 callback. Plain games export `pen:main` with no arguments or results. The host accepts repeated imports of the same exchange function. It uses `memory`, `pen:allocate` and optional `pen:reset`, falling back to `squid:memory`, `squid:allocate` and `squid:reset` when needed. Plain mods require `pen:allocate`. The Goose host binds `wtime:allocate` to the chosen allocator in a private copy and invokes `wtime-aot --cdylib`. Each guest runs in a separate process. A restore reuses the compiled library with new linear memory and globals. The Goose host and worker exchange copied, length-prefixed numeric packets. Guest memory views stay inside the callback, which reacquires the base after guest allocation. Mods and kernel batches continue to use the interpreter.

Development `run` and `desktop` sessions using the worker cache native guests of at least 128 KiB under the platform cache's `pen/wasm/guest-v1` directory. Smaller modules compile directly. Pen uses the staged module, compiler launcher and ELF, backend and native CPU features to identify a build. It checks the SHA-256 digest of a private copy before loading it. Only a guest that passes the opening handshake can populate the cache. Use a trusted cache directory. If the launcher cannot establish ownership and permissions, it skips the cache. Use `--no-wasm-cache` to skip reads and writes for one run or `pen clean` to remove the entries. Shipping builds and benchmarks compile independently.

This mode uses Bash, named pipes, and two native Goose FFI targets built with `goosew --target c` and the system C compiler. It trades a cold compilation and interprocess copies for faster guest execution. Run trusted game builds. The native worker is a separate process with the current user's permissions.

Both compiled Linux guests and compiled browser guests skip interpreter code generation at load. The first local kernel batch needs interpreter bytecode and creates it on demand. A worker pool compiles its own isolated copy. The external compiler and the interpreter receive the same guest with the same memory budget.

## Frame mods

Use `pen run --game GAME --mod DIR --mod OTHER` or `pen desktop GAME --mod DIR`.
Each directory supplies `mod.wasm` and a [manifest](../docs/mods.md) such as
`{"name":"sticky","capabilities":["observe","input"]}`. A bare module
path, as in the Rust guest example, grants both capabilities. Headless
play defaults to 1920×1280. Set `--size WxH` to change it.

Headless runs and movie captures settle at startup by default. Use
`--settle` for the same behavior in a window. Goose prepares the opening
draw before the first live input and sends asset events on that tick.
With `--no-settle` the guest starts immediately and gets the asset events
on the following tick. Goose loads the catalog synchronously, so the events
arrive together. Rust can spread them over several ticks. Record the input
when comparing runs with different loading schedules.

On each live tick, every observer sees the same original events.
Input-only mods see an empty list. Pen checks the entire reply before
appending up to 64 events per mod in argument order. A failed call or
invalid answer stops that mod. Replay uses the recorded events directly.
The first mod runs inside the player. The Linux development launcher
starts a separate Goose VM for each additional mod, with no file or
environment grants. Each mod has a 64 MiB linear memory limit and
a 100 ms execution deadline. Packaged players support one mod.

## Comparing saves and replays

By default, the data directory for a checkout uses `game.name` from
`pen.json`. Exports use `name` from `game.json`. An explicit `--data DIR`
overrides both. Older builds could put saves for unrelated checkouts in
the same `pen` directory under the platform data root. Those files stay
in place. Copy a previous quicksave to the game’s directory only after
confirming which game it belongs to.

For a prebuilt game, `--assets DIR` replaces its asset root and `--scene FILE` selects an initial scene. A scene save requested by the game updates that file. Quicksaves still use `--data`. Replays use their recorded initial state.

Use `--history` to keep rewind checkpoints in headless runs. Windowed sessions, development and replay already keep them. Pen retains the checkpoint at or before the last 30 seconds of simulation, subject to memory and frame limits. Bug reports include that recent interval. A complete input recording still starts at the beginning of the run.

Use `--trace FILE` on a live run or a replay. Each line contains a zero-based tick position, the FNV-1a hash of its recorded input and the hash of the last accepted render packet. The hashes are 16 hexadecimal digits. Live-only kernel events are excluded. A rewind writes the ticks executed again from the checkpoint, so positions can repeat. The input recording keeps the final branch.

After a rewind, `step=N` follows the recorded inputs up to the old head. `resume` switches back to live input at the current position. This lets you inspect a past frame before deciding where to branch.

```sh
pen-goose/out/pen diverge demo.penrec --game "$CANDIDATE" --against "$REFERENCE"
```

Pass two bundle directories to compare the published packet and the resulting snapshot at each frame. Each side uses its own game module, catalog and state adapter. The report stops at the first difference and gives the reference values first. Omit `--against` to check two independent instances of the same bundle. Add `--aot` to run compiled guests.

The default save payload is opaque. Select `{"format":"ink-persist-v1"}` in `assets/saved.json` to enable Ink section reports and optional [declared migrations](../docs/saved-types.md). The guest gets the original state first. When a restore report identifies reset sections with declared conversions, the host converts only those sections and retries once in a fresh guest. Scene loads use the guest’s own scene operation. A missing file or `{"format":"opaque"}` leaves every lane under the guest’s control. The Web export includes an explicit default when necessary.

## Checking gameplay with seeded input

```sh
pen-goose/out/pen fuzz --game "$GAME" --seed 41 --runs 3 --frames 120 --out replays
pen-goose/out/pen fuzz --game "$GAME" --script-file replays/seed-41.steps
```

The first command plays three independent sessions at 960×640 without drawing. With no flags the defaults are seed 1, ten runs and 600 frames per run. The generator chooses keys, chords, clicks, drags, wheel moves, console commands and actions on visible, enabled UI nodes. A checkout can supply ranges in `src/tunables.json`. Saves stay in memory and service replies are deterministic.

Pen checks each render packet and requests a snapshot every 30 frames and at the end. On a failed check it shortens the sequence, confirms it in a fresh session and writes `seed-N.steps` under `--out` (default `.pen/fuzz`). Use the second command with the reported path to replay the checks. The ordinary `run --script-file` command can also read the script. Add `--aot` with the Linux guest worker installed to reuse a compiled module across trials.

## Exporting and shipping a game

Run these commands from the Pen repository. `--project` compiles the checkout through its language plugin. Use `--game` to package an existing bundle directly.

```sh
pen-goose/out/pen export --project "$GAME" --out "$GAME/dist/loose"
pen-goose/out/pen check "$GAME/dist/loose"
pen-goose/out/pen build --game "$GAME/dist/loose" --out "$GAME/dist/player"
"$GAME/dist/player/play" --frames 5 --shot frame.png
```

`export` writes the guest, loose assets including unused files, game metadata, scene, translations and presets for verification. The game metadata excludes plugin settings and compiler grants. Neither exporting nor packaging sends reports to a configured endpoint.

`build` defaults to the current checkout and writes a Linux player to `.pen/package`. The browser default is `.pen/web-export`. A Linux folder has a `play` launcher and a second launcher named after the game when the name is available. Both start in the package directory. Choose an output under `.pen`, `dist` or `target` inside a checkout, or choose a separate directory outside. Pen stages the output alongside its destination and replaces it on success. A rebuild keeps the player's `data` directory. Keep other personal files outside the output tree.

Set `SOURCE_DATE_EPOCH` to an integer number of seconds since 1970 to
give every file and directory the release time. The Linux launcher uses
GNU `find` and `touch` on the staging tree before publishing. Tar
members, including those in the browser's `game.tar`, use the same time
and have an upper limit of 8,589,934,591 seconds. Check a release with
`scripts/reproducible.sh pen-goose/out/pen CHECKOUT FRESH_OUTPUT`.
That script clears its output directory before running both builds.

A native folder includes a version manifest in `game/files.json`. A checkout build saves the version under `.pen/store`. Use `--store DIR` to choose another store or to retain versions when packaging prebuilt bundles. The patch command accepts two native folders or stored version IDs (including unique prefixes).

On Windows and macOS, the native Goose file service streams the player
and compiled guest into a folder export. It checks the player stamp and
hashes the bytes it writes. Large files entering the version store use the
same routine. The CLI receives the digest for the manifest. Linux and
archive builds run the same copy loop in the CLI.

Run the conformance script with the player you plan to ship. Linux,
Windows and macOS launchers accept `packets DIR` without opening a
window. A package built with `--aot` uses its bundled guest worker.
On Linux, use absolute paths for files outside the installation.
The launcher stages individual external files in a private directory
and publishes screenshots, traces and recordings only on success.

```sh
player="$GAME/dist/player/play"
"$player" packets "$PWD/pairs" --script-file "$PWD/tests/conformance.steps"
```

For a Linux package built with `--desktop --gpu`, run
`scripts/smoke.sh "$player" FRESH_OUTPUT EXPECTED_PAIRS` to check a
30-frame capture and compare the packets with a reference. The script
clears the output directory first. It requests a software adapter by
default. Set `PEN_SMOKE_GPU=1` to exercise the hardware adapter.
Measure time to the first complete frame with `just cold-start "$player"`.
This uses the packaged WebGPU device. For Mesa software Vulkan use
`PEN_COLD_START_FLAGS=--software scripts/cold-start.sh "$player" 180000 1`.

```sh
pen-goose/out/pen patch old-player new-player --out update.patch
pen-goose/out/pen apply update.patch installed-player
# The installed player can also update itself
./other-player/play apply update.patch
```

The patch writer and installer stream files in 4 MiB chunks. The writer
temporarily stores the compressed file and delta candidates beside the
output. The installer needs room beside the current game for one complete
copy of the replacement. It publishes only after verifying every file.
Updates keep the PENPATCH v1 format used by Rust Pen.

Only install patches from a trusted source. They can replace the player itself. The updater verifies the source version and reconstructed file hashes before replacing the package. It keeps player saves in `data`. Patches apply to native folders, excluding web exports and tar archives.

A checkout can prepare store builds from `pen.json`. For example, add these sections alongside `game` and `compiler`.

```json
{
  "steam": {"app": 1234560, "depots": {"linux": 1234561}, "branch": "beta"},
  "itch": {"target": "studio/game", "channels": {"web": "html5-review"}}
}
```

With your own IDs, `pen build --steam --itch --label "beta 2"` writes Steam app and depot scripts to a sibling `steam/` directory and prints both commands. Use `pen build --web --itch` for a browser game. The default itch.io channels are `linux` and `html5`. Steam reuses configured depot scripts already in that directory.

Only add `--upload` when you intend to publish. Choose a clean output folder without player data. Steam uses the account in `STEAM_BUILD_USER` with an existing steamcmd login. Butler reads `BUTLER_API_KEY` from its environment. Set `PEN_STEAMCMD` or `PEN_BUTLER` to override the executable. If the first tool fails, Pen stops before running the second.

An output ending in `.tar` creates a ustar archive for any native target. By default the build uses the local `out/player-bin` and targets its architecture.

```sh
pen-goose/out/pen build --game "$GAME" --out game.tar
mkdir -p dist/game
tar xf game.tar -C dist/game
cd dist/game
./pen --allow-files . -- --data data --frames 5 --record-input demo.penrec --shot frame.png
./pen --allow-files . -- --data data --replay demo.penrec
```

When Binaryen is installed, `build` optimizes the packaged copy of `game.wasm` with `wasm-opt -O3 --all-features --disable-gc --debuginfo`. Pen's guests don't use Wasm GC, and Binaryen would otherwise write types that wtime's ARM64 backend refuses. The plugin output and loose `export` stay unchanged. Pen checks the guest ABI, keeps Squid metadata and remaps embedded base64 JSON source maps. A digest and tool version prevent a second optimization of the same bytes. Use `--no-optimize` to preserve the original bytes or ship an external source map. Without `wasm-opt`, the build warns and keeps the original module. CI uses Binaryen 133.

To ship a separate Linux player, use `build --runtime PATH` with a `player-bin` built from the same Goose sources and launcher scripts. The CLI checks a source fingerprint and the Linux ELF architecture before publishing. The fingerprint is a compatibility check. Use trusted builds. `--target x86_64-unknown-linux-gnu` checks the target without cross-compiling. Platform devices and launcher scripts come from the CLI installation.

The extracted executable runs from the package root with access to that directory. It needs no development launcher, compiler or plugins. Keep private files out of the assets directory. The packager follows the catalog, nested JSON strings and WGSL includes. It also keeps files named in guest Wasm, `captions.json`, `saved.json` and files of unknown types. The packager writes batches to a temporary file and renames the completed archive. Each source file must fit in memory.

Packaging runs 60 frames in a separate guest instance at 1920×1280 to generate the startup order in `assets/scenes.json`. This scan sends no live input. The first frame has zero elapsed time and the rest advance by 1/60 s. A failed scan stops a checkout build. For an external bundle that requires live services, `--game` reports a warning and ships without prefetch hints.

With the optional worker installed, `pen build --aot --game "$GAME" --out game.tar` also packages a compiled library for the build machine's architecture. Start the extracted package with `./play --frames 120`. Add `--desktop` to the build for interactive play and use `./play --headless` for an unattended run. The launcher checks the original Wasm digest before using the library. Rebuild the package when the guest changes. The compiler stays on the build machine.

On x86-64, the shipping player and `build --aot` guest both default to x86-64-v2. Use `build --cpu x86-64-v3` or, for Linux games, `build --cpu native` to compile the guest for a different CPU. This implies `--aot` and passes the preset to the x64 backend of `wtime-aot`. The chosen CPU must be supported by the machine that runs the package. Development sessions keep the compiler's native default.

On Linux x86-64, install Zig before building the player to link the device
helpers against a baseline Linux sysroot targeting glibc 2.28. For the
extended WebGPU library (`--ray-query` or `--hdr`), install cargo-zigbuild
as well. The build respects an explicit `CC` or Cargo target linker.
With the system compiler, the helpers can inherit your distribution's
minimum CPU and glibc requirements. The `--cpu` option only changes the
guest. To exercise complete packages on older CPU models, set
`QEMU_X86_64` to an emulator with `openat2` support when running the Linux
tests with `--guest-aot` installed. CI uses QEMU 11.1.4. Ubuntu 24.04's
QEMU 8.2 returns an unknown system call when opening the packaged game.

Use `pen build --worker-deadlines` to give each kernel batch a 500 ms budget, including context setup. A timeout produces error 14 and discards the worker. The next batch starts with a fresh VM. Gameplay can use `--aot` independently. Headless runs default to a synchronous, isolated interpreter.

Interactive Linux, Windows and macOS games size their pool to the available CPUs, up to eight. Each slot starts an isolated worker process when it first receives work. Use `PEN_KERNEL_WORKERS=auto` to enable that policy in headless runs. Set `PEN_KERNEL_WORKERS=3` on the CLI or a packaged player to run kernel batches asynchronously on three workers. Positive counts are capped at 16. Zero selects synchronous execution and advertises zero workers. Playback uses the recorded answers.

The browser starts a dedicated Web Worker for each active slot, limited to the reported CPU count or eight, whichever is smaller. Each worker instantiates the same compiled player module in separate memory. Goose runs the guest and combines the results. The browser adapter copies messages between instances and keeps the module, requests and replies out of local storage. With no Worker API, the browser runs kernels synchronously. A failed worker makes the pool unavailable for the rest of that session.

Each worker runs the same AOT executable with file access limited to a private pool directory. A batch snapshots the input and its context before dispatch. Each worker processes a contiguous range in its own Wasm instance. The host collects replies in submission order, joins ranges in input order and reports a single result on a later tick. A failed range fails the batch. Rewind, restore and hot reload retire older replies. At most 64 batches can be outstanding, after which a new request gets an unavailable reply. Small batches can cost more to dispatch than to execute locally. On Linux, parallel mode requires Bash 5.1 or later and space under `/var/tmp` for a copy of the module and outstanding packets.

Run `pen check-workers DIR` on a native package or its game directory, or run `./play check-workers` inside the extracted package. This checks worker initialization and runs the fixture's `double_fixed` probe if present. With deadlines enabled, it also checks `spin_forever` with a 40 ms timeout and repeats `double_fixed` to verify recovery.

## WebGPU on Linux

The renderer groups opaque draws that support `vertex_instanced` by mesh,
material and selected detail level. Each instance supplies a transform
and four parameters. Two materials that declare `instanceParameters`
can share a batch if all other render state and the active field match.
Retained batches with fixed GPU slots keep those slots. Smaller retained
batches can accept immediate draws with the same mesh and catalog material.
Poses, morph targets, outlined geometry, mesh-owned
instance streams and custom uniform data stay separate. Each directional
cascade and local shadow face uses its own visibility test. A mesh outside
the main camera can still cast a shadow. Only opaque, lit materials with
shadows enabled write the depth used for contact shadows.

A material can use one image for several purposes. Pen builds mip levels
in the image's color space and shares the storage across GPU views.
Normal maps and scalar factors in the surface atlas read the stored
bytes directly. A standalone occlusion, roughness and metallic texture
at binding 4 uses the image's original format. Supply a linear texture
when the shader expects linear values.

The camera divides the view into 16×9 tiles and 24 depth slices for
local lighting. A cell holds the first 256 overlapping lights in packet
order. Reflection probes share one list across the six faces of a capture.
A shadow-casting spotlight uses one depth layer and a point light uses
six adjacent layers. Reordering the packet leaves a returning light's
layers intact. Moving the light or changing a caster refreshes the
affected shadows. Resizing the atlas invalidates all its layers.

An ordinary GPU sprite shader can sample the linear scene at
`@group(0) @binding(4)`. Its dimensions track the internal render scale.
All HUD sprites see the same image, including a clear-only scene. A
sprite with `scene_filter` instead samples the display image left by the
preceding filter. The game and developer console keep separate overlays.

Translucent mesh materials with `scene_filter` run before other
translucent geometry, in packet order. The first filter reads the opaque
HDR image. Each following filter sees the previous result at binding 14
and the original opaque depth at binding 15.

Use `PEN_GPU_TIMES=1` or the developer console's `frame 1` command to see
draw calls, instanced draws, instances, triangles and culling counts.
These count the main scene, excluding depth and inset passes.

At 32 instances or more, batches with declared bounds share a compute
dispatch. The renderer compacts visible transforms by view and detail
level, then submits indexed indirect draws. It retains GPU buffers and
uploads changed ranges. Batches that would exceed the WebGPU storage
binding limit stay on the CPU. As in Pen, timing-only logs omit indirect
instance and triangle totals. During a developer session Goose calculates
these totals from the visible bounds on the host. The `gpu_instances`
field counts inputs to the compute pass, including offscreen geometry.

The camera, shadow layers and reflection captures share one buffer for
CPU-selected instances. The depth and color passes use the same camera
range. For compute culling, retained instances occupy the front of the
input buffer so adding immediate geometry leaves their slots intact.
The renderer reuses the previous sort order after checking the number
of eligible draws, their indices and their current sort keys. It also
reuses a cluster's inverse transform when the model matrix matches bit
for bit. Visibility and camera parameters are recomputed each frame.
The renderer compares 80-byte rows, merges gaps of up to four rows and
skips unchanged ranges. `PEN_FRAME_TIMES=1` reports the number of bytes
written and the number of writes after `uploads` for each frame.

`just pen-goose --gpu` builds a headless WebGPU device. Add `--desktop` to build the windowed version. A C compiler, Python 3, curl, a Vulkan driver and a working Vulkan loader are required. The build downloads and checks the wgpu-native v29.0.1.1 release for Linux x86-64 or AArch64. Python generates Goose declarations from the bundled header. All device logic and callbacks are written in Goose and built with `goosew` native FFI. The host and the game player are still built with `goosew` Direct Wasm64 and `wtime-aot`.

The host reads the files. A native GPU device can run the same Goose
image and instance decoders on inputs up to 8 MiB. It keeps decoded
texels until the upload and returns only the format and dimensions.
The host receives copied instance records for culling. Larger inputs,
the software renderer and web players use the local decoders.

For Vulkan pipeline caching, hardware ray queries and HDR on Linux, build with
`just pen-goose --hdr --desktop` and run with `--gpu`. The `--ray-query`
flag selects the same build. The [acceleration structure](platform/wgpu-ray-query.patch),
[display](platform/wgpu-display.patch), [pipeline cache](platform/wgpu-cache.patch)
and [WGSL validation](platform/wgpu-validation.patch) extensions keep the public
wgpu-native v29.0.1.1 headers and link wgpu-core 30.0.1. Building that
platform library requires Cargo, libclang, Git and patch. Cross-compiling
it for ARM64 also needs the Rust target and an ARM linker or cargo-zigbuild.
The ordinary `--gpu` build uses the release binary.

On a supported Vulkan adapter the extended device reuses Rust Pen's
per-adapter pipeline cache in `$XDG_CACHE_HOME/pen/pipelines` (by default
`~/.cache/pen/pipelines`). Goose passes the bytes to wgpu for driver and
adapter checks. It replaces the file atomically on shutdown after creating
pipelines. An incompatible cache starts empty. A missing extension,
unwritable cache directory or unsupported adapter still permits rendering.

The native WebGPU device compiles render and compute pipelines on up to
three Goose workers. The device waits for a pipeline on first use and
collects all outstanding results before submission or rollback of a shader
trial. Set `PEN_GPU_WORKERS=0` for serial compilation or choose 1 to 3
workers. This setting is independent of the game's kernel workers.

During startup Pen collects texture references from the first scene,
including retained and inset draws. Up to three workers decode PNG, JPEG
and GTEX images while the host prepares meshes and the device computes
exposure. The opening batch is limited to 64 images, 16 MiB of source
data and a 64 MiB decoded image budget. The device compares source bytes
before using a result, so even a same-size edit takes effect.

The native device also decodes mesh JSON, packed meshes and procedural
mesh recipes and builds meshlets on a cache miss. After the opening scene,
Pen remembers up to 128 large meshes and images used during play. It
saves catalog and dependency indexes after a successful run in
`$XDG_CACHE_HOME/pen/assets/preload-v1`
under a hash of the ordered names. On subsequent runs the host reads at
most one candidate per picture (32 KiB through 8 MiB). A Goose worker
prepares one job at a time and retains up to 64 MiB of file and decoded
data. Pen reopens each file when the scene needs it and reuses a result
only if every source byte matches. Missing, stale or unfinished entries
use the normal loader. Set `PEN_ASSET_PREFETCH=0` to skip learning and
background work. `PEN_FRAME_TIMES=1` reports hits, prepared entries and
retained bytes when the worker shuts down.

Set `PEN_HDR=1` for a window on a compatible display. For example,
`PEN_HDR=1 pen-goose/out/pen desktop "$GAME" --gpu` asks the window
for extended sRGB, scRGB or HDR10 in that order. Goose uses the reported
headroom and reference white when available. Without HDR support, the
window stays in SDR. Scripts, screenshots and video recording select SDR
at startup. Pictures requested during HDR play use Pen's display decoder
to convert to sRGB before PNG readback.

### Experimental lighting on native wgpu

Both options use WGSL through wgpu-native. They are independent and off by default. Select Ultra ray tracing in the game to test either option.

Games can bind both switches to the existing game preferences. For example, reserve indices 25 and 26 for the saved choices and leave index 27 free for a host event.

```sh
WGPU_BACKEND=vulkan PEN_RAY_PREFERENCES=25 pen run --gpu --project "$GAME"
```

With a base index of 25, Pen sends three preference events at startup and after reload.

| Index | Meaning |
| --- | --- |
| 25 | 0 uses the regular lighting path, 1 selects Gaussian surfels |
| 26 | 0 selects SVGF, 1 requests RayDenoiser |
| 27 | Number of controls available, 1 for lighting or 2 for both. Treat an absent event as unavailable. |

Choose a base between 0 and 61. Send both choices with the game’s other preferences when a setting changes. Only the two saved indices belong in the preference array. The capability event is input only. Pen applies changes from accepted frames and resets the affected render targets and lighting history. Explicit `PEN_SURFELS` and `PEN_RAYDENOISER` settings take priority over saved choices at launch. The game can change either during play. With the binding unset, Pen leaves all game preferences alone.

```sh
PEN_SURFELS=1 pen run --gpu --project "$GAME"
```

This replaces the dynamic diffuse probes at Ultra with ReSTIR GI and a Gaussian surface cache. The approach draws on [QuasiRay’s use of oriented surface samples](https://github.com/jordan-gibbs/QuasiRay/blob/94582fd62344d703ed4ee0f9f5121d5d60608202/docs/rendering.md). Pen estimates the position and normal of each patch from ray hits at runtime. It blends up to four nearby patches, weighting their light by distance and surface alignment. It uses Pen’s existing mesh traversal and requires no asset conversion.

Look for `Gaussian surface cache enabled` in the log. Surface data adds 3.5 MiB to the ordinary 131,072-entry cache. Rendering indirect rays instead of using probes can substantially increase frame time. To check blending and rejection on a Vulkan device, run this from the repository root.

```sh
WGPU_BACKEND_TYPE=Vulkan uv run --no-project --with wgpu==0.33.0 python pen-goose/tests/surface_cache.py
```

To try experimental neural denoising with Ultra ray tracing on Vulkan, run

```sh
WGPU_BACKEND=vulkan PEN_RAYDENOISER=1 pen run --gpu --project "$GAME"
```

The startup log reports `RayDenoiser: Vulkan net8rq, 16 layers` when the filter starts. Leave `PEN_RAYDENOISER` unset to use SVGF. Pen falls back to SVGF above 2.2 million padded ray pixels or the storage binding limit. The neural filter can cost up to 161 bytes per padded ray pixel in additional GPU storage. In one 720p cistern test on a GeForce RTX 4080 SUPER it reduced residual light after a lamp switched off and added about 5 ms to median frame time. Other adapters remain untested.

The [Goose implementation](src/gpu_neural.goose) combines direct, indirect and reflected light. It uses fixed exposure, estimated reflectance, specular hit distance and Pen’s depth and motion history. Shadows and ambient occlusion keep their existing filters. Pen’s upscaler is unchanged. The [packed model](src/neural_model.bin) ships with the native runtime. See [RayEngine and Open Image Denoise attribution](LICENSE-RayDenoiser). To regenerate or verify the model from the pinned upstream weights, run these commands from the Pen repository root.

```sh
python3 pen-goose/tools/raydenoiser/model.py
WGPU_BACKEND_TYPE=Vulkan uv run --no-project --with numpy --with wgpu==0.33.0 python pen-goose/tools/raydenoiser/verify.py
```

Goose selects the shared Pen hardware traversal shader for shadows,
reflections, ReSTIR and DDGI when supported. Newly visible catalog meshes
append to the existing ray data. When a buffer grows, the GPU copies
the old range and the renderer uploads only the new geometry. Generated
brushes occupy a replaceable range at the end. Set
`PEN_GPU_SURFACE_LOG=1` to see the mesh and instance build counts
(`blas` and `tlas`). Set `PEN_GPU_RAY_QUERY=0` to use the portable compute
path. This path is automatic in the browser and on devices without the
extension.

```sh
just pen-goose --desktop --gpu
pen-goose/out/pen run "$GAME" --gpu --size 640x480 --script "wait=4 shot=frame"
pen-goose/out/pen desktop "$GAME" --gpu
pen-goose/out/pen build --desktop --gpu --game "$GAME" --out gpu.tar
python3 pen-goose/tests/test_gpu.py
python3 pen-goose/tests/test_desktop.py --gpu
```

Inside the extracted GPU package use `./play --gpu`. Without that flag the same package plays in software. For an offscreen screenshot, run `./play --headless --gpu --frames 6 --shot frame.png`. This opens the Vulkan adapter without initializing SDL. The device also handles Opus requests during offscreen movie capture. The WebGPU path executes mesh and sprite WGSL, including local and built-in `#include` modules. It draws indexed meshes, retained instances and animated skins into a half-float scene with optional 4× MSAA. It uploads field patches and local lights, packs surface maps in a compute pass and applies exposure, color grading, tone mapping and scene filters before the HUD. Sun cascades, spot and point lights cast shadows. A depth pass supports contact shadows. The renderer computes half-resolution ambient occlusion and sky lighting. It builds a roughness-filtered reflection cube and accepts grids of spherical harmonic light probes. Perspective cameras can use a volumetric fog grid with local media and camera history. Other views use analytic fog.

Use `--gpu --frame-budget 16.67` to target 16.67 ms of GPU work per frame. Pen adjusts scene resolution in sixteenths of the requested scale, down to half, with at least 30 pictures between changes. Window size, HUD resolution, recorded packets and simulation timing stay independent of this adjustment.

Set `PEN_STARTUP=1` for elapsed time since the native player started. The player reports the program load, GPU setup, first game frame, first completed picture and settling as they occur. `--no-settle` skips the settling phase. Set `PEN_BUILD` while compiling to embed a release label for benchmark JSON and local crash diagnostics. A label supplied at launch cannot change the compiled value.

On Linux, set `PEN_PROFILE_FRAMES=120` to print median and 95th percentile phase durations and exit after 120 measured frames. The first 90 frames are excluded by default. Change that with `PEN_PROFILE_WARMUP` and add `PEN_TRACE_OUT=frames.json` for a Chrome or Perfetto trace with frame, guest, host and render tracks and packet sizes. `PEN_SMOKE_FRAMES` supplies a frame limit when `--frames` is absent.

`PEN_FRAME_TIMES=1` prints host phase times, instance buffer writes and field updates on each completed frame. For native WebGPU scenes, the submission line measures scene preparation, command encoding, encoder finish and queue submission without GPU timestamp queries. Encoding adds the player's command generation time and the device's CPU time consuming commands. `shadow_reused` counts draws replayed from native render bundles and `shadow_recorded` counts draws newly recorded. A light view with at least 16 visible draws in a list of up to 4,096 entries can use a bundle. Commands and bindings must match. Buffer uploads still carry each frame's transforms, and the two alternating joint buffers keep separate bindings. Small views, larger lists, the camera pass and the browser use direct draws.

For a fixed scene, try `PEN_PROFILE_FRAMES=120 pen run --project . --gpu --headless --size 1280x720`. The report separates frame, submission and GPU time. Read them as overlapping views. The host can wait on the previous picture while submitting work, and the guest can run during rendering with `--overlap`. Submission details cover synchronous 3D draws. Only nonzero phases appear in the tables.

The GPU table breaks down scene time into geometry, depth pyramid and deferred draws, decals and swarms, reflections, velocity, direct shadows, ray tracing, reservoir resampling, denoising, composition, transparency (including particles and lines) and outlines. `scene_other` covers the remaining work. The console and `PEN_GPU_TIMES` retain the combined scene time. Pass medians may come from different frames.

Headless profiling without pixel copies allows CPU preparation to overlap the preceding picture, then waits for that picture before submitting another. This bounds queue growth. With timestamps, the device returns the preceding picture's result. The first measured response is excluded to avoid counting warm-up work, and the last picture can still be in flight. Check the sample counts. Without timestamp support only the completion wait is available. Interactive play without profiling still polls without waiting.

For profiled headless WebGPU runs, `--screenshot FILE` reads the last accepted picture after the frame loop. Each timed frame still submits its rendering work. The frame timings exclude that final transfer and PNG encoding. Scripted captures and movies still read pixels when requested. A paused capture reuses the submitted picture without advancing the simulation or temporal effects.

Set `PEN_GPU_BACKTRACE=1` to append the Linux device's native call stack to a WebGPU validation error. The stack covers the device process. A shader rejected during a live edit still leaves the last working shader active.

Set `PEN_GPU_TIMES=1` for render scale and pass times in milliseconds.
The log separates shadow, culling, volume, scene, probe tracing,
blending, borders, relocation, packing, subsurface, opaque, post
and overlay work. The last field is their total. `cluster_input` and
`tlas_input` count the full light grid and ray instance data in bytes.
The corresponding `_upload` fields measure host writes, including gaps
between nearby changes that share a single write. `kept` counts reused
local shadow faces. `probes`, `rays` and `scroll_in` track DDGI updates.
With timestamp queries the native device reports the latest completed
sample. Up to four samples can be in flight. If all slots are busy, the
renderer skips sampling that frame and keeps drawing. Until the first
result arrives, unavailable times are -1. On devices without timestamp
queries the total measures queue completion and individual times are -1.
Direct window presentation can report CPU and GPU timings without
reading pixels. Captures still return the requested frame. To measure
host frame time, read `total` from the `frame N` lines. The `gpu at N`
lines report separate device timings. The developer tools support
`gpu` for the adapter name and `frame 1` to enable measurement.

The physical sky path builds transmittance and scattering tables, then draws clouds against scene depth. Terrain heightmaps, water and foliage arrive through packet extensions 65001–65003. Automatic exposure meters the HDR image before the HUD. Headless runs that request pictures also submit intermediate frames when the meter or camera history needs them. These submissions stay on the GPU and do not read pixels back. Camera cuts reset adaptation.

Materials opt into decals with `"decals": true`. The renderer batches projected boxes by material, uses the stencil to select receivers, and reads depth without changing the surface. Lit decals multiply the surface color. Unlit decals paint over it. Physically based decals can combine color, normal, occlusion, roughness, metallic and emission.

A packet can render secondary cameras into material textures or normalized
split-screen rectangles. A material that shows its own feed sees the previous
completed picture. Sprites using that file name still see the authored image.
A target with zero width or height uses 256 for that dimension. Nonzero
dimensions have a minimum of 16. The view must be right-handed.

Split cameras have separate depth, exposure and motion history. Their
rectangles follow packet order, with black outside the views and the last
view on top. Scene filters, insets and HUD sprites run over the composite
at the full viewport size. Use the full WebGPU browser profile for these
cameras. The same renderer runs on desktop and in headless captures.

Rectangular, disk and tube lights use the same LTC lookup tables as the reference renderer. Projectors can share up to eight 32×32 images. The renderer repacks a slot when its source changes.

Skinned meshes support looping step, linear and cubic clips. Pen blends weighted layers, applies inverse bind matrices and uses explicit joint updates last. A compute pass applies per-draw morph weights before skinning. Shadows, velocity and visible surfaces share each deformed vertex buffer.

Dynamic diffuse global illumination (DDGI) traces rays to estimate indirect light and visibility. On the portable path, Goose builds a bounding volume hierarchy for each mesh and a second hierarchy for the visible instances. Games can specify a probe volume or let Pen fit the volume to the scene. Wide scenes use a moving grid near the camera and a second grid for distant geometry. After warmup, the renderer prioritizes probes by visibility, age and changes to geometry or lighting.

The first ray-tracing tier calculates sun shadows and ambient visibility. The second adds reflections and diffuse bounce. The third uses ReSTIR to reuse diffuse and specular samples across nearby pixels and recent frames. Before the opaque pass it traces the point and spot lights that ask for shadows and filters the fraction of their light that arrives. Each of the four brightest at a pixel gets its own ray, and one more ray stands for the rest, up to 256 lights in all. Materials multiply that fraction into their own lighting, so albedo and normal maps keep their detail and brightness matches the other tiers. Surfaces missing from the thin G-buffer, such as displaced vertices, use the shadow maps instead, and so does light passing through the back of a surface. Lights without shadows and area lights stay in the material pass. Without DDGI it stores indirect radiance in a spatial hash table. When DDGI is active, secondary hits read the probe grid. Ultra traces at the internal scene resolution whenever the largest reservoir fits. The first two tiers start at half resolution except on targets up to 128×128. All tiers reduce both axes together until 64 bytes per ray fit the storage binding limit, capped at 128 MiB. On a stationary multisampled Ultra view, the variance-guided filters accumulate more direct and reflected light samples. During rewind it reconstructs the lighting history from the restored checkpoint. Rust's asynchronous asset loading can change its initial frame count, so stochastic samples can differ on the same recorded inputs.

The mesh sampler follows `quality.filtering` on each frame. Zero limits linear sampling to the finest mip level. One enables trilinear filtering, and values from 2 to 16 select the maximum anisotropy. Changing this setting rebinds materials when they next draw, keeping their textures resident.

Screen-space global illumination draws indirect light from nearby surfaces. Screen-space reflections use two depth layers and the previous resolved HDR image. Render scale controls the scene resolution independently of the display. The renderer can reconstruct at display resolution with temporal history or use edge-adaptive spatial upsampling. It applies the corresponding texture mip bias and retains display-sized history across changes of internal resolution. Temporal anti-aliasing shifts the projection through a Halton sequence at 1× MSAA and uses a centered footprint at 4×. The camera, retained instances, explicit motion records and successive joint palettes supply motion vectors. For other draws in the main view, Pen compares each mesh and material with its placements in the last frame and infers the motion. It leaves a draw still when the match is unsure: the group gained or lost members, another placement was nearer, or the draw jumped farther than its own size across much of the view. Send a motion record when that matters. Camera cuts discard history. Depth of field and motion blur run before exposure metering.

Opaque materials with `"subsurface": true` use a two-pass, depth-aware diffusion profile. It spreads red light farther than blue and preserves edges against unmarked surfaces. Translucent surfaces can sample the opaque picture at multiple resolutions and the nearest depth. With order-independent transparency enabled, the renderer accumulates weighted color and coverage separately. It derives a second fragment entry for standard color shaders. Other shaders and overlays retain the sorted pass. Overlay meshes remain faintly visible through nearer objects. The final image can use bloom, FXAA, sharpening, grain, flare, depth outlines and stencil-masked color shifts. Insets have their own cameras and can appear between sprite layers. Each frame crosses a pipe for GPU commands and readback. The renderer owns the material cache, binding layouts, draw order and copied uniform data. Only the device sees native WebGPU handles.

Use the optional Pillow-based comparison to check a prebuilt bundle against Rust Pen. Supply a new directory to keep the screenshots, absolute difference image, logs and recordings. The command checks recording equality first and reports mean absolute RGB error in 8-bit levels. Add `--aot` to run the guest with the optional native guest worker. Use `--max-mean 0` to require exact RGB or `--gdev` for the 105-frame gameplay sequence.

```sh
python3 pen-goose/tests/compare_render.py BUNDLE --rust-pen /path/to/pen --out /var/tmp/pen-comparison
```

### Baking lightmaps

With the Linux GPU device installed, run `pen bake-lightmaps job.json --out lightmaps`. No window or language compiler is needed. The job lists instances with inline triangles or a `mesh` path relative to the job. A mesh can supply positions, normals, indices and a second UV set in `uvs1`. When any target lacks secondary UVs, the baker projects connected faces onto planar charts and packs them into the atlas. Non-target instances still cast shadows and contribute to indirect lighting.

```json
{
  "width": 256, "height": 256, "samples": 64, "bounces": 2, "gutter": 2,
  "instances": [
    {"triangles": [[[-1,0,-1], [-1,0,1], [1,0,1]], [[1,0,1], [1,0,-1], [-1,0,-1]]]},
    {"mesh": "wall.mesh.json", "albedo": [0.8,0.2,0.1], "bake_target": false}
  ]
}
```

`--size N` overrides both dimensions. The compute pass uses 1–256 samples per texel and 1–4 bounces, configurable with `--samples` and `--bounces`. The output directory contains `lightmap_irradiance.exr`, `lightmap_directional.png`, `lightmap_shadowmask.png` and `lightmap_manifest.json`. The manifest preserves target triangle order. Readbacks and file writes use strips, while the GPU must hold the full atlas and its intermediate images.

## Linux desktop

Run `just pen-goose --desktop` to build the AOT host and the optional device executable. The latter uses `goosew`’s native FFI backend, a system C compiler (`CC`), SDL2 and libopusfile. On Debian or Ubuntu the runtime packages are `libsdl2-2.0-0` and `libopusfile0`. Use a compiled checkout or a bundle.

```sh
pen-goose/out/pen run --project "$GAME" --window
pen-goose/out/pen desktop "$GAME" --size 960x640
pen-goose/out/pen build --desktop --game "$GAME" --out desktop.tar
mkdir -p dist/desktop
tar xf desktop.tar -C dist/desktop
dist/desktop/play
```

The packaged `play` launcher starts the AOT player with access to the package directory and saves to `data/`. Bash connects its streams to the Goose device process. The player runs the guest, mixes sound and renders software frames. The device reads SDL events, presents pixels, decodes Opus bytes and queues stereo samples. A resizable window preserves the logical dimensions given by `--size`. Keyboard, text composition, mouse, up to 16 controllers and touch feed the session. Use `--frames`, `--script`, `--record-input`, `--replay` and `--shot` as with `run`.

Games can query and change the physical window through the platform
service. `display_query` returns the mode as its value, followed by
`[width, height, 0]` and a list of `[width, height, fullscreen]` triples.
`display_apply` takes the mode, width and height in `a`, `b` and `c`.
Choose 0 for a normal window, 1 for a borderless window or 2 for
fullscreen. Exclusive sizes must match a display mode. On Wayland the
compositor controls the display and fullscreen uses its desktop size.

A successful change saves `[mode,width,height]` in `display.json` in
the game data directory. An explicit `--size` overrides that choice on
launch. The next frame after Apply uses the chosen resolution for
rendering and input. A restored choice takes effect on the first frame.
Dragging a window edge only scales the presentation. Movie capture
keeps the original frame size for the duration of the recording.
Replays use the recorded service replies and leave display settings alone.

Desktop sessions use real elapsed time. `--fps 30` fixes the simulation step and paces playback against accumulated deadlines. Replays use recorded intervals. Headless runs and movie captures default to 60 fps. A pause excludes time spent waiting, and a single step on the real clock advances by 1/60 s.

`PEN_PRESENT_MODE` selects display synchronization. On a WebGPU window with a native X11 or Wayland swapchain surface, `auto-vsync`, `auto-no-vsync`, `fifo`, `fifo-relaxed`, `immediate` and `mailbox` map directly to the adapter's supported `WGPUPresentMode` values. Software windows and SDL2 fallbacks map those six values to SDL2's two synchronization choices (`auto-vsync`, `fifo` and `fifo-relaxed` request vsync; `auto-no-vsync`, `immediate` and `mailbox` do not) and retry without sync if renderer creation fails. The device requests 48 kHz stereo samples based on its queue depth and observed frame intervals. Movie audio uses its own mixer and clock.

Use `pen desktop GAME --gpu --overlap` or `./play --gpu --overlap` for live play. The player polls one tick early so the next simulation can run while the device draws. This can add one frame of input latency. Software rendering can overlap SDL presentation only.

With `--headless --gpu --overlap`, the native player draws each tick,
including during scripted play. The device holds one submission result
while the host simulates the next frame and prepares its GPU commands.
On fixed headless ticks with no new input, the AOT worker can also run
the following guest step during command preparation. This requires a
known empty input, an ordinary step or scripted wait, and no pending
checkpoint, service replies, mods or kernel work. The host drains the
guest reply before any device traffic. It compares the full request
with the next tick’s input and consumes the copied reply exactly once.
The host checks the previous submission before sending the first
command chunk, accepting the packet or writing settings. Adaptive resolution
needs the previous frame’s timings and waits before choosing the scale.
Screenshots, saves, timeline changes and kernel requests also synchronize
the two sides. Replay, debugging, movies
and network sessions use the ordinary schedule. With
`PEN_GPU_SURFACE_LOG=1`, `queued` counts deferred submissions and
`readbacks` counts copies of pixels to the CPU. Frame timings include
the wait for a previous submission in rendering time. For a queued tick,
`guest` includes concurrent work through the reply read. Only `wait` is
exposed on that tick. Each submission
line carries the frame number it describes.

On a Linux GPU window, `pen-window-gpu` attaches a `WGPUSurface` directly to the SDL2 X11 or Wayland window and blits finished textures directly to the swapchain without CPU readback, preserving the logical aspect ratio and letterboxing. Live play, windowed replays, development sessions, and scripted frames between captures all present directly from GPU memory. Captures, recordings, color filters and GPU timing still read back only the frames that need CPU pixels. When the Vulkan driver cannot present to the window surface (for example, software lavapipe without DRI3, or with `PEN_GPU_SURFACE=0`), the device falls back automatically to headless WebGPU readback and SDL2 upload.

Live desktop and web sessions accept HTTP and HTTPS addresses up to 2,048 UTF-8 bytes. The player rejects whitespace, controls and double quotes. The desktop device asks SDL to open the address. The browser requests a new tab with `noopener,noreferrer`. The browser may report an unavailable window handle even when a tab opens. Headless runs and replays never open a browser.

Desktop clipboard access is off by default. For a trusted game, pass `--clipboard` to `pen desktop GAME` or to the packaged `./play` launcher. The game can then read and replace desktop clipboard text. Pasted text appears in input recordings. Replay uses recorded replies without accessing the clipboard. Embedded NUL characters in copy requests produce a failed reply.

Run `python3 pen-goose/tests/test_desktop.py` with FFmpeg, ffprobe, Xvfb, xauth, xdotool, Pillow with XCB, and the standalone test prerequisites. It starts an isolated X server and a dummy audio device, checks captured pixels, records live events, replays the packaged game and inspects the audio blocks sent by the player.

A visible, focused text box in the UI packet positions the input method. Both players send composition length and caret in Unicode characters. Ending input or dropping focus clears the composition. Committed text arrives as one event per printable character.

Desktop and browser players hide the system pointer when the frame requests it, except while the developer console needs it. Hold the right mouse button to request pointer lock. While locked, the game receives raw motion followed by the updated position in game pixels. Wheel deltas are positive down, with 100 pixels per line.

Desktop and browser players track up to 32 simultaneous contacts. One finger drives the pointer until a second finger joins. The game then receives pan and pinch gestures. Losing focus cancels the active contacts.

Desktop and browser players assign gamepads stable slots. Both stick axes are sampled together before applying the radial dead zone. Disconnecting a controller releases held inputs before the slot is reused. Haptic requests target the connected controller in that slot. Rumble requires SDL2 force feedback on Linux or a browser with a dual-rumble actuator.

## Shipping a browser game

Build the CLI and the browser player, then export a compiled game into a static site.

```sh
just pen-goose
just pen-goose --web
pen-goose/out/pen build --web --game "$GAME" --out dist/site
python3 -m http.server 8000 --bind 127.0.0.1 --directory dist/site
```

Open <http://127.0.0.1:8000/> and select **Play**. Use a browser with WebAssembly memory64, Web Audio and the selected graphics API. Software builds use WebGL 2 for display. Saves are scoped to the page path. Preferences and input bindings use the same localStorage keys as Rust Pen (`pen.preferences`, `pen.engine-preferences` and `pen.bindings`). Use separate origins for games that should have independent settings.

A full export uses WebGPU when the opening 60 frames need a 3D scene. Pass `--gpu` if a game starts in a 2D menu and switches to 3D later. Full WebGPU exports with the inspection API load common assets together and fetch individual `.mesh.json` files on first use. Deploy the entire output directory, including nested `assets/` paths. Software and compact exports keep meshes in the archive.

### Embedding a browser player

A full export provides `pen_web.js`, `pen_web_bg.wasm`, `game.wasm` and the optional `scene.bin`. The page and the test API share the same game and scene. The compact profiles omit the test module. The supplied page loads only the player during normal play.

To use a different page, put it beside the export and start from a user gesture. Give the canvas a CSS size. Its initial backing resolution follows the device pixel ratio.

```html
<canvas tabindex="0" style="width: 480px; height: 320px"></canvas>
<button id="play">Play</button>
<output id="status"></output>
<script type="module">
  import {start} from './pen_web.js';
  document.querySelector('#play').onclick = async event => {
    event.target.disabled = true;
    await start(document.querySelector('canvas'));
  };
</script>
```

For separate game files, pass `game`, `manifest`, `catalog`, `assets`, `scene` or `devtools` paths as the second argument to `start`. Paths are relative to the page. Set `onDemandAssets: true` to let the Goose renderer request meshes, material files and their dependencies as needed. Audio assets are copied into the mixer at startup. The `qualify` option enables canvas inspection, including the same numeric developer requests as the guest console.

To compare a game with `pen packets`, initialize the checks with the default export from `pen_web.js` and call `await qualify(game, scene, inputs)`. The first two arguments are byte arrays. Use an empty array of bytes for a game without a scene. The inputs are `Float32Array` packets. The result contains copied output packets followed by the final `GDEVSAVE` bytes. `qualify_frame` returns the frame diagnostic, `qualify_services` checks the simulation digest and `qualify_platform` exercises the browser devices. Node can initialize the synchronous checks with `initSync({module})` and the contents of `pen_web_bg.wasm`.

### Browser execution and storage

With WebAssembly JS Promise Integration (JSPI), the page can run compiled guest modules directly. Without JSPI, one worker runs the same Goose player and the browser runs each compiled guest in its own worker. Each guest keeps private memory. A 64 KiB buffer carries copied bytes in chunks between a guest and the player. Goose decides which functions to invoke, validates each response and handles snapshots. The player shares its own memory with the page for input, graphics, files and audio. A blocked guest call fails after 60 seconds on this worker path. The Goose interpreter remains available for modules the browser cannot compile.

WebKit and the worker path need cross-origin isolation. On WebKit, growing an unshared memory64 can copy several GiB during startup. The WebKit player uses shared memory even with JSPI. It uses the worker bridge if the browser cannot decode shared text views. Serve the page and its workers with `Cross-Origin-Opener-Policy: same-origin` and `Cross-Origin-Embedder-Policy: require-corp`. The development server supplies these headers. For a static export on HTTPS or localhost, Pen's service worker can add them on a single automatic reload. An embedding page must also allow cross-origin isolation.

Static sites use Pen’s service worker on HTTPS or localhost. The browser caches the files it uses. You can replay visited scenes offline. New scenes may need meshes that have not been cached. For a complete local copy, serve the export directory or unpack the ZIP and serve its contents. The cache version includes every original file and the worker template. `pen web` keeps serving development files directly.

The Goose exporter writes deterministic gzip and Brotli copies for files of at least 1,024 bytes when gzip saves at least 10%. It keeps Brotli if it meets the same threshold. A server can serve these files with the matching `Content-Encoding`. The worker checks for Brotli support and falls back to original files on plain static hosts. The encoder uses a 32 KiB match search, so sizes differ from the original quality-11 Brotli output.

Add `--zip dist/game.zip` to package the site for upload. Keep the ZIP outside the site directory. The exporter streams large game bundles in 1 MiB chunks and warns about itch.io upload limits. The archive uses ZIP32.

The web build produces three precompiled players. Each site ships its selected player under the name `player.wasm`. The table gives measured sizes for the players listed in [QUALIFICATION.md](QUALIFICATION.md). Gzip sizes use level 6.

| Player | Example build options | Wasm bytes | Gzip bytes |
| --- | --- | ---: | ---: |
| Software | `--web --web-compact` | 5,255,844 | 1,253,439 |
| 2D WebGPU | `--web --web-features web-2d` | 5,910,516 | 1,412,169 |
| Full WebGPU | `--web --gpu` or `--web --web-features web-3d` | 8,531,049 | 2,077,318 |

`PEN_WEB_HOST=DIR` selects a built Goose browser host for `pen web` and ordinary web exports. Use `PEN_WEB_COMPACT_HOST=DIR` for compact exports and feature lists that select a smaller player. Supply a copy of `out/browser` or install just the selected player as `player.wasm` with its matching `index.html` and JavaScript files. The development server needs the full player. A missing entry page or module stops the export before replacing the previous site.

Use `--web --gpu --web-compact` for automatic selection. It chooses the 2D WebGPU player when the catalog has no meshes, there is no scene file, and all 60 prefetch frames can draw without a 3D scene pass. Otherwise it keeps the full renderer. Later levels can have different needs. If a level requires a scene pass, the 2D player reports the missing capability and stops. A game with later 3D levels should select `web-3d` explicitly.

The 2D player includes custom sprite shaders, tilemaps, layered shapes and screen-space lines. The full player adds meshes, scene filters, post-processing and 3D passes. Use a comma-separated feature list such as `--web-features render-2d,gamepad` to select a compatible player. An empty list selects the compact software build unless `--gpu` is set. Shared services remain in the binary. This selects among prebuilt players and does not compile custom Cargo features.

The shared browser services include `file-saves`, `replay` and WebSocket viewing with `netplay`. As in Rust Pen, a page can use `?spectate=` but cannot join a game via `netRelay`. The `deferred-shaders` and `video` options select the full WebGPU player.

For video textures, set a material’s `texture` to a bundled YUV4MPEG2 file (`.y4m`) and send `video_streams` records in the frame. The native and browser WebGPU players index 8-bit 4:2:0 frames, use the stream rate and guest time for playback, and honor seeks while paused. The final directive for a shared texture wins. The renderer uses Pen’s BT.709 shader for limited or full range and honors JPEG, MPEG-2 and PAL-DV chroma siting. Streams must have even dimensions up to 8192 per side. The indexed data budget is 32 MiB per file and 64 MiB total. Idle streams leave the cache after 180 rendered frames. The browser reads the bundled asset on demand from its existing in-memory archive.

In a checkout, the CLI list takes precedence over `web.features` in `pen.json`, which takes precedence over `web.mode` (`"2d"` or `"3d"`). Unknown feature names and invalid configurations fail the export. For example, a 2D game with gamepad input can set

```json
{"web":{"features":["render-2d","gamepad"]}}
```

Add `--gpu` to `pen build --web` to require WebGPU for the same WGSL pipelines, compute tasks and scenes as the Linux GPU player. This export requires a WebGPU adapter and a secure context such as localhost. GTEX v3 recipes use separate color planes so 1024×1024 RGBA images fit within browser memory regions. The working set supports up to 24 full-size planes, shared across the recipe's live intermediates. Goose uploads textures in batches, releases their decoded CPU pixels, and keeps the device resources across frames. The browser copies the finished texture directly to a WebGPU canvas. With an accessibility color filter active, the browser reads the pixels into Goose and uploads the filtered result to that canvas. Existing game shaders that use derivatives in nonuniform control flow receive a browser warning unless the shader explicitly specifies the diagnostic.

A checkout that declares `compiler.devtools` builds both programs for the site. A loose game can provide `devtools.wasm` next to `game.wasm`. The exporter optimizes each guest separately and includes the full player. Omit `--web-compact` for these games. The tools run from the bundle with their own state, without a compiler or watcher.

Append `?qualify` for unattended browser checks. The page starts automatically. Wait for the canvas to report `data-ready="true"` and check `data-frame` and `data-packet` for the displayed frame. `data-events` holds up to 512 recent input events, excluding asset notifications and service replies. The browser may require a key or click before sound starts.

Launch an exported game with `?replay=movie.penrec` to play a recording the page can fetch. A `#replay=DATA` fragment takes priority. It contains the recording compressed with raw DEFLATE and encoded as unpadded URL-safe base64. Use the same game build for playback. The recording supplies its starting checkpoint and viewport. Playback pauses at the end and Ctrl+Shift+P resumes live input. In the development console, stop an input recording to reveal a download and a replay link. The file and the link contain the same game state and recorded inputs.

Drop a recording onto a running game to play it at its recorded resolution. Drop a GDEVSAVE file to load it at the next live frame. Pen checks the state in a separate guest before replacing the current session or updating the quicksave. If a restored frame is malformed, the page keeps the failing packet field visible while the previous game runs. A successful load or reload clears the message. Replay URLs accept recordings only. The console can also open a file chooser, export a save or capture a screenshot. If the browser blocks a download, use the on-screen link. Dismiss it to release the page's copy.

The browser stores native GDEVSAVE bytes in IndexedDB under the same keys as Rust Pen. Each page path has separate game and console autosaves, a quicksave and a scene save. On startup Pen reads the game autosave. Every five seconds it checks for changed snapshots and queues writes. Game-requested saves and normal game exit wait for the commit. Closing a tab between saves can lose recent changes. Browser storage limits and site data settings still apply.

The web player measures real elapsed time between game ticks. During replay it polls the page on every repaint and waits for the recorded interval before advancing the guest. The picture stays visible while waiting.

In static exports the browser compiles supported game modules directly. Goose chooses the ABI, validates the handshake and packets, and decides when to restore or replace an instance. `web/engine.js` exposes WebAssembly calls, suspension and memory copies. Restores reuse compiled code with separate memory. Unsupported layouts and browser compilation refusals fall back to the interpreter before gameplay starts. A running guest that traps is never retried in another engine. Development sessions keep the interpreter for tracing.

When the browser runs the player on the page thread, Goose periodically yields during Deflate decoding and mesh instance generation. The player keeps its decoding position and generator state across those pauses. A player running in a worker already leaves the page thread free.

For a full WebGPU export, set `window.penOptions` before starting the player to warm selected catalog materials while other frames play. For example, set `window.penOptions = {onDemandAssets: true, preloadMeshMaterials: ["glass.material.json"], preloadInsetShaders: ["glass.wgsl"]}`. The first list names material files, the second names their shaders that also need a preview pipeline. The renderer schedules at most one background variant per frame and leaves a compile slot for the current picture. Mesh geometry and texture uploads wait for a draw. Development and 2D exports ignore these hints.

WebGPU starts at most one render pipeline per repaint, with up to three compiling at once. The first draw that needs a pending pipeline waits for it. Once two pictures are outstanding, Goose waits for the GPU before polling the next input. This keeps the queue bounded. It can increase startup time on software WebGPU devices. The browser tests delay both compilation and queue completion to verify that backpressure stops and resumes presentation.

The default uses the same Goose software renderer as the desktop player. The browser build uses `goosew`’s `stdlib-web` and JavaScript host for the canvas, virtual files, input and sound. The player advances one simulation step per browser frame. Audio follows the Web Audio clock. When a game first needs sound, a second instance of the same compiled Goose module receives copies of the sound commands. It mixes 48 kHz stereo in 800-sample blocks and normally keeps about 50–67 ms of output queued. After three blocks without a new game packet, the AudioWorklet queue can grow by two blocks (33 ms) to cover worker and decoder delays. When updates resume, the queue drains to its usual size. A dedicated worker runs the Goose mixer with its own `MemoryFS` snapshot of `catalog.json` and referenced sound files (synced on development asset reloads) and decodes mono/stereo Ogg Opus streams off the page thread via WebCodecs `AudioDecoder` (falling back to `AudioContext.decodeAudioData` when WebCodecs is unavailable or for multichannel layouts). On secure origins with AudioWorklet, the worker sends copied stereo blocks directly to the audio thread so loaded clips, synths, new WAVs and streaming Opus all keep playing across page stalls. When AudioWorklet is unavailable, the same worker still performs mixing, file reads and Opus decoding and transfers mixed stereo blocks to a lightweight scheduled `AudioBufferSourceNode` bridge on the page (falling back to the page thread only when Web Workers are unavailable).

Set `?audio-latency=interactive`, `balanced`, `playback` or a duration in seconds to request a browser latency hint. The development console reports the browser's base and output latency in milliseconds, separately from the mixer queue. It also exposes live bus levels, underruns, mute and solo.

For a focused check of exported games, use `PEN_WEB_BROWSER=webkit python3 pen-goose/tests/test_browser.py --replay-only` or select `firefox` or `chromium`. The test replays a 21-frame native recording from links and a dropped file, checks pixels and the packet hash, then repeats without JSPI. Set `PEN_WEB_EXECUTABLE` to the selected browser if it lives outside Playwright's installation.

After building both targets, run `python3 pen-goose/tests/test_browser.py` with the desktop device built, the native test prerequisites below, Playwright and a compatible Chromium. Set `PLAYWRIGHT_MODULE` to an absolute module path and `PEN_WEB_EXECUTABLE` to the browser binary when using external installations. The test compares WebGL pixels with native captures after a key press, compares 4,800 interleaved audio samples per sound fixture with the Linux player and verifies that preferences reach local storage while game files stay in memory. After building the Linux GPU device, run `python3 pen-goose/tests/test_browser.py --gpu` to match CI. This also covers switching from direct GPU presentation to screenshot capture, isolated previews, skinned geometry, split texture uploads, a compute atlas and scene filters on Chromium’s software adapter.

## 3D mesh particles

GPU players support extension 65005. A pool of up to 262,144 cube particles advances once per accepted picture, including frames skipped between captures. Repeating the seed keeps the simulation running. A changed seed or flag 16 replaces the pool. Pen resolves scene depth before the simulation, runs three compute passes, then draws the surviving instances indirectly.

## 2D worlds

GPU players draw extension 65009 before base shapes. The 2D camera controls center, zoom and rotation. Tilemaps use packed atlas cells with animation and orientation flags. Sprites support pivots, rotation, tint, nine-slice borders and flips. Sorting by layer and optional world Y happens across materials before batching adjacent atlas draws.

With lighting enabled, circle and rectangle emitters feed up to six radiance cascades. The player reuses the light field while the grid and emitters are unchanged. Lighting can replace the backdrop or modulate a transparent sprite and tile layer. Each cascade buffer is limited to 128 MiB.

## 2D shapes

Extension 65008 draws rounded rectangles, ellipses and capsules with solid or gradient fills, borders, shadows and rounded clipping. GPU players draw base shapes behind sprites and insets, then overlay shapes and screen lines. Up to 65,536 shapes share one instance buffer per frame.

## Selection outlines

GPU players read extension 65007 to select mesh draws by packet index. Each style controls color, hidden color, feathering, width and interior opacity. The mask uses the animated mesh, resolved scene depth and the packet’s depth bias. The shared jump-flood shader expands the mask up to 64 pixels before post-processing. A frame can select up to 2,048 draws across 256 styles.

## Debug lines

With `--gpu`, extension 65006 draws world-space strokes after translucent geometry and screen-space strokes after sprites and insets. It supports depth testing, X-ray color and opacity, on-top lines, anti-aliasing and connected dashes. The width and dash period use pixels. Clipping a world-space segment at the near plane changes how much it advances the dash pattern.

## Particles and ribbons

WebGPU players evaluate emitters from their clock and seed. Particles use the material texture or a soft dot and support flipbook animation, gravity, drag, directional lighting, fog and soft depth fades. Ribbons join consecutive points that share an ID, material and blend mode. Their texture coordinates follow the length of the trail. These passes run after translucent meshes and before overlays.

## Convex solids

Both renderers build solid geometry from the face planes in each accepted packet. They group triangles by material, generate world-aligned UVs and reuse geometry while the planes are unchanged. Generated meshes stay separate from the catalog. A degenerate face normal rejects the packet and leaves the previous picture intact.

## Local reflections

The native and browser WebGPU players keep up to eight local reflection probes. The renderer ranks probes by priority and distance from the camera, with a bias toward resident probes. Each frame captures up to the requested face budget. A new revision or a rising capture flag starts a fresh cube. Materials continue sampling the last complete cube until all six faces and their filtered mip levels are ready. Headless runs advance this work between screenshots.

## Mesh assets

Use `pen gltf model.glb --out src/assets` to import the default scene's triangle meshes, materials, textures and lights. Both commands also accept JSON glTF, external buffers and base64 data. Use `--name` to choose a stable file prefix and `--shader` to select the material shader. The importer keeps skinned meshes and GPU instances in local space. It bakes the node transforms into ordinary static meshes.

- `pen import-scene room.gltf --out src/assets --scale 2` also exports a neutral scene hierarchy and a re-import preset. Use `--scene FILE` to override the scene path. The scale changes root node transforms. Use suffixes `-col`, `-convcol`, `-colonly` and `_LOD0`, `_LOD1` for collision and detail groups.
- `pen gltf crowd.glb --vat 30` samples the skinned mesh's clips at 30 frames per second. It emits a VAT1 texture in GTEX, a material and a default shader. Use `--vat-shader KEY` to choose an asset key. Existing shader files are preserved.
- Repeating the command leaves identical files untouched and removes obsolete generated assets listed in the previous import manifest. Invalid input is rejected before publication. Files are replaced individually.
- Normal and anisotropy maps use authored tangents when present. Otherwise the importer derives tangent frames from UV0 and splits vertices at seams. It duplicates all vertex channels, including sparse morph targets, across each split.


The Linux and browser players and `pen check` share a reader for loose mesh JSON, plain and compressed PMSH (v1 and v2), and PMRP instance recipes. A mesh keeps its catalog key and `.mesh.json` suffix in a packaged game. The reader identifies the format from the data. A failed read discards the incomplete channels.

Use `pen texture IMAGE [--out NAME.ktx2]` to convert a PNG or JPEG. It builds a full mip chain with straight alpha and linear-light color filtering. Use `--linear` for normal maps or other data and `--flat` for a single level. Name the base key in materials. A 4×4 block-aligned image produces BC7, ASTC, ETC2 and RGBA variants. Other dimensions produce RGBA only and remove older compressed variants after the fallback is written. Encoding runs on one CPU thread.

### Font atlases

`pen font FONT [--out NAME.ktx2] [--em 48] [--width 512] [--range 4] [--chars TEXT] [--weight N]` reads TrueType, CFF and CFF2 outlines from OpenType fonts, including the first face in a collection. It writes one linear RGBA8 KTX2 level and a JSON file with glyph positions, advances and vertical metrics in ems. Take the median of RGB for sharp glyphs and sample alpha for smooth outlines and shadows. Reusing an output key removes stale format variants.

By default the atlas contains printable ASCII. Missing characters and duplicate code points are skipped. The weight option sets the `wght` axis with other axes at default values. The reader applies `avar` mappings before rounding the weight coordinate. It interpolates missing `gvar` point deltas and uses `HVAR` for advance widths when present, falling back to phantom points. `MVAR` adjusts the ascent and descent. For CFF and CFF2, the baker evaluates Type 2 charstrings, local and global subroutines, font matrices and variation blends. It measures cubic curves directly and skips hinting. Encoding runs on one thread. The current limits are 1,048,576 pixels per cell and 8,388,608 per atlas.

Loose PNG and JPEG textures get a full mip chain on the GPU. GTEX v2 and KTX2 supply their own levels. For `name.ktx2`, the player looks for the first supported variant in the order `name.bc7.ktx2`, `name.astc.ktx2`, `name.etc2.ktx2`, `name.rgba.ktx2`, then the original file. Provide an RGBA option for devices without the corresponding compression family and for software playback. KTX2 supports raw and zlib-compressed levels.

GTEX v3 embeds a JPEG and an image recipe. Both players run the same Goose decoder and filters. Recipe targets use power-of-two dimensions up to 1,048,576 pixels in total. The graph accepts up to 32 nodes with backward references. Color mips average in linear space and normal mips renormalize the result.

The packager writes PMSH v2 with byte-plane compression or PMSH v1 when smaller. It rounds positions and normals only when the author specifies `precision`. Recipes, secondary UVs and vertex colors use the compressed JSON envelope so those channels survive shipping. Existing PMSH and PMRP files are validated and copied unchanged. Authored levels of detail survive packaging. For a rigid mesh whose shader declares `const bounds_margin = 0.0;`, GPU players draw the simplest level with at most one pixel of projected error. Motion, depth and outline passes use that same index range. A positive margin permits conservative culling and keeps the full geometry. Undeclared bounds disable both optimizations. GPU players consume baked flat meshlets and cluster hierarchies. On Linux the renderer builds missing clusters the first time a visible, opaque, rigid mesh uses its original indices. It skips outlines, displaced geometry, skin, morphs and persistent instances. The cache uses the positions and indices of the mesh, so material changes can reuse the same data. The browser only consumes clusters supplied in the bundle. Extension 65010 selects ordinary draws, flat clusters or a cut through the hierarchy with a pixel error budget. The main view performs frustum and normal-cone tests. Outlined draws retain their discrete level of detail. For static, nonplanar meshes with at least 128 triangles, the packager groups neighboring triangles into meshlets of at most 64 vertices and 124 triangles and records bounding spheres and normal cones. For meshes with at least 768 usable triangles, it tries to build up to eight levels of replacement groups. Quadric simplification preserves group boundaries and point contacts. Children and parents switch together at the same projected error.

The GPU renderer detects forward and reversed depth from the perspective projection, including infinite far planes. Orthographic views keep the current convention. Insets can use a different direction from the main camera. Changing depth direction rebuilds the affected pipelines and discards temporal history. The renderer waits for the required material pipelines on a switch, so it can show geometry while Rust is still compiling that variant.

On Linux, adapters with the WebGPU native `MultiDrawIndirectCount` feature can submit each set of meshlets in one indexed draw command. For a hierarchy, the GPU writes the number of selected clusters directly into the count buffer. Browsers and other adapters issue individual indirect draws. Set `PEN_GPU_MULTI_DRAW=0` to compare that fallback on Linux.

Each visibility phase groups meshlet dispatches by pipeline and uploads
camera uniforms in pages of 64 draws. With `PEN_GPU_TIMES=1`, `meshlet_slots`
counts the available records across both phases, `multi_draw` reports the
active device feature and `draws` counts each scene draw once, even when
the second phase retests occluded geometry.

Within a frame, ordinary draws with the same material reuse the first
draw's pipeline choices. Mesh buffers, shader parameters and packet order
remain specific to each draw. Insets, posed meshes, persistent instances
and extended inputs retain their own setup.

GPU players reuse per-draw uniforms when the transform, material binding, parameters and extra shader inputs match the preceding frame. If a shader receives fewer extra inputs, unused lanes return to zero. The renderer combines adjacent changes into at most 32 buffer writes per scene and retests visibility against the current camera.

The main camera builds a depth pyramid from the opaque pass for clusters and for forward-depth transform batches. Transform batches use the previous view when available, so an uncovered object can take one frame to appear. Flat meshlets and cluster hierarchies get a second check against current depth before decals. Camera cuts and changes to resolution or sample count discard the old depth. Shadow views cull independently.

For source meshes of 64 KiB or more, `pen build` caches the packed result under `$XDG_CACHE_HOME/pen/meshlets/packed-v1` (default `~/.cache/pen/meshlets/packed-v1`). The key covers the entire source. A changed input, damaged entry or unavailable cache triggers a fresh build. `pen clean` clears the meshlet cache.

For nonplanar meshes with at least 256 triangles and no embedded instances, omitting `lods` enables automatic detail generation. The packer tries errors of 0.25%, 1% and 4% of the largest axis and keeps each level that saves at least a quarter of the preceding triangles. Set `"lods": []` to opt out. The Goose simplifier adapts [meshopt-rs 0.1.2](LICENSE-meshopt-rs). Run `pen --licenses` for its notice.

The GPU renderer can draw meshes with persistent records. Use an opaque material and a WGSL `@vertex fn vertex_persistent` entry point. Locations 3 through 7 are the five `vec4f` values of one record. The player expands fixed-point data and seeded scalar graphs once per mesh. The software renderer draws the base geometry only. The GPU path supports levels of detail, morph targets and animation clips. Explicit joint matrices override the animated pose in packet order.

## Recording movies on native platforms

```sh
pen-goose/out/pen run --game "$GAME" --gpu --fps 29.97 --frames 300 --record clip.mp4
pen-goose/out/pen run --game "$GAME" --replay demo.penrec --mute --record replay.webm
```

Install FFmpeg on PATH for `--record`. Use the same flags on a Windows executable, the program inside a macOS application bundle or a Linux `play` launcher. On Windows and macOS the player starts FFmpeg directly, sends the frames over a pipe and places the finished movie in the requested location only after encoding succeeds. A folder with spaces is fine. For headless recording with Opus, include the desktop device when packaging. Goose mixes 48 kHz stereo up to each frame boundary. Pauses and the developer overlay stay out of the recording. The encoder pads odd dimensions to even sizes. MP4 and MKV use H.264 and AAC. WebM uses VP9 and Opus. Allow temporary space under `/var/tmp` for the encoded movie and uncompressed sound. Set `PEN_RECORD_PCM=audio.f32` to keep the interleaved little-endian float samples.

Use `--mute` to omit the audio track and skip audio output on desktop. For Ogg Opus input, use a build with `--audio`, `--desktop` or the active GPU device and install libopusfile. On desktop, `--audio-buffer N` overrides `PEN_AUDIO_BUFFER`. The SDL2 device rounds up to a power of two from 64 to 32,768 samples. The default is 512.

## Shared sound support

Measure WAV and procedural `.sound` files with `pen loudness FILE...`. For Ogg Opus, build with `just pen-goose --audio` or `--desktop` and install libopusfile. The offline codec opens no display or audio device. The AOT host measures at the source rate and reports integrated LUFS, inter-sample peak in dBTP and duration.

```sh
pen-goose/out/pen loudness effect.wav music.ogg
pen-goose/out/pen loudness --normalize --lufs -23 --ceiling -1 effect.wav
```

`--normalize` replaces each input in place, subject to the peak ceiling. It scales WAV samples, the Opus header gain or the recipe peak. Use `--targets FILE` with JSON such as `{"target":-23,"peak":-1,"sounds":{"music.ogg":-20}}`. A filename override takes precedence over `--lufs`. Files that are silent or within 0.1 dB of the computed gain stay unchanged.

Desktop and web use the same 48 kHz Goose mixer. One-shots and persistent voices support start offsets, looping, pitch, fades and gliding controls. The mixer resamples at 32 taps per sample, renders 128 frames at a time and carries unused samples into the next device buffer. Each bus has lowpass filtering, three-band EQ, compression, sidechain ducking and reverb routing.

Spatial sources use the listener or camera, distance and directional gain, Doppler shift, occlusion, optional binaural filtering and reverb zones. A partitioned stereo convolver handles generated rooms and the game's optional early reflection taps in extension `65004`. Six synth modes support envelopes, retriggers and a resonant filter. The granular mode mixes seeded, overlapping grains.

The player reads mono or stereo integer and float WAV, evaluates bounded `.sound` recipes and supports Ogg Opus up to 64 MiB per file. It decodes short clips once on first use. For WAV and Opus longer than 12 seconds it keeps the encoded data and reads up to eight independent streams in windows of 16,384 source frames. Linux uses libopusfile for seeking. For Web Audio, Goose splits logical Ogg streams and assembles self-contained ranges with decoder history. When several voices reuse a short clip at a different sample rate, the mixer caches converted blocks as it reads them. This cache is limited to 8 MiB per session and resets on asset reload.

## Regenerating the Goose protocol

Run `just sync-protocol goose` after a change to `protocol/schema.json`. It builds the Goose generator independently of the host, so it works even when `src/packets.goose` is missing. To check the committed constants without writing them, run `pen-goose/out/pen codegen --out pen-goose/src/packets.goose --check` from the repository root. The default `just sync-protocol` continues to run the Rust and Squid generator.

## Architecture (`pen-goose/src/`)

| Module | Responsibility |
| --- | --- |
| `reload.goose` | Development session, candidate state transfer and asset validation |
| `main.goose` | CLI parser and command dispatcher (`--game`, `compile`, `build`, `run`, `bench`, `packets`, `inspect`, `test-guest`, `test`, `diverge`, `new`, `check`, `gltf`, `codegen`) |
| `player.goose`, `options.goose`, `package.goose` | Shipping entry point, shared runtime flags and Linux and web packaging |
| `browser.goose`, `web.vert`, `web.frag` | Browser input, audio output and WebGL presentation |
| `gpu_web.goose`, `gpu_reader.goose`, `../web/webgpu.js` | Browser WebGPU bindings and the command reader shared with Linux |
| `gpu.goose`, `wgsl.goose`, `gpu_wire.goose` | Material shaders, local and built-in includes, batched draws and device instructions |
| `gpu_scene.goose`, `scene_data.goose`, `gpu_atlas.goose`, `gpu_post.goose` | 3D passes, camera and draw buffers, skinning, field patches, texture packing and display transform |
| `gpu_depth.goose`, `gpu_pyramid.goose`, `scene_lights.goose`, `gpu_opaque.goose`, `gpu_insets.goose` | Shadow cameras, depth resolves, occlusion, atmosphere, translucent backgrounds and overlay views |
| `gpu_environment.goose`, `gpu_volume.goose` | Sky reflections, light probes and temporal fog grids |
| `animation.goose`, `gpu_skin.goose`, `gpu_morph.goose` | Animation clips, joint palettes and morph targets |
| `gpu_draw.goose`, `gpu_temporal.goose`, `gpu_velocity.goose`, `gpu_motion.goose` | Temporal anti-aliasing, screen-space reflections, velocity, depth of field and motion blur |
| `gpu_area.goose`, `ltc.goose` | Area lights, projector images and linearly transformed cosine tables |
| `gpu_oit.goose`, `wgsl_oit.goose`, `wgsl_tokens.goose` | Weighted transparency and mesh shader variants |
| `gpu_decals.goose` | Projected paint, multiplicative and physically based decals on marked surfaces |
| `gpu_sky.goose`, `gpu_outdoors.goose` | Atmospheric scattering, cloud marching, terrain, water and foliage |
| `gpu_post.goose`, `gpu_bloom.goose`, `gpu_effects.goose` | Metering, exposure adaptation, bloom, sharpening and display-space post-processing |
| `gpu_native.goose`, `gpu_callbacks.goose`, `gpu_device.goose`, `window_gpu.goose` | Linux WebGPU resource management, readback and native device entry points |
| `desktop.goose`, `window.goose`, `window_modes.goose`, `window_wire.goose`, `window_keys.goose` | AOT player transport, SDL2 device, Opus decoding and key translation |
| `browser_sound.goose`, `web/sound.js`, `web/speaker.js` | Browser mixer instance, clock, meter exchange and Web Audio output |
| `mixer.goose`, `recipe.goose`, `resample.goose` | Clip cache, persistent voices, stereo mixing and deterministic sound graphs |
| `audio_source.goose`, `opus_device.goose`, `ogg.goose` | On-demand WAV and Opus decoding, independent stream cursors and Ogg page ranges |
| `audio_dsp.goose`, `synth.goose` | Bus routing, filters, dynamics and procedural voices |
| `spatial_audio.goose`, `rooms.goose`, `reverb.goose`, `convolution.goose` | Listener and source placement, reverb zones, impulse responses and stereo convolution |
| `plugins.goose`, `plugin_abi.goose`, `plugin_lifts.goose`, `plugin_component.goose`, `plugin_session.goose`, `plugin_io.goose`, `plugin_child.goose`, `plugin_process.goose`, `plugin_wasi.goose` | Compiler sessions, component bindings, WASI and code generation via `pen:plugin@0.4.0` |
| `wasm_dec.goose` | WebAssembly binary decoder and bytecode compiler (Core 1.0, sign-ext, sat-trunc, bulk memory, multi-value, reference types/`externref`, tail calls, SIMD128) + `squid:abi`, `squid:tests`, `squid:traps`, `squid:kernels`, and `name` custom sections |
| `wasm_vm.goose` | Resumable stack-based Wasm bytecode VM with linear memory, multi-table support, SIMD128 and relaxed SIMD execution, and `squid:traps` site reporting |
| `mods.goose` | Manifest capabilities, isolated frame calls and event merging |
| `guest.goose` | Session Protocol v2 host over both `pen:guest/1` and Squid ABI 8 (`squid:host/1::call_array_f32_array_f32`), `GDEVSAVE` snapshot codec, and `squid:tests` runner |
| `aot_client.goose`, `guest_aot.goose`, `aot_callback.goose` | Optional native guest compilation, instance lifecycle and copied packet transport |
| `services.goose` | Live platform queries, action bindings and capture, preferences, locale tables, captions and recorded answers |
| `saves.goose` | Version 2 player saves, scene files, lineage and five rotating backups |
| `settings.goose` | Game and engine preferences, persisted action mappings and environment overrides |
| `noise.goose` | Seeded simplex noise for point samples and heightfields with fBm or ridged octaves |
| `kernels.goose` | Isolated kernel batches, optional parallel slots, context upload, hash verification, caching and live capabilities |
| `packets.goose` and `protocol.goose` | Generated schema constants, integer bounds, key codes, input frame encoder and 266-lane render packet decoder |
| `retained_scene.goose` and `canonical.goose` | Transactional retained updates, ordered draws, previous transforms and resolved frame hashes |
| `render.goose` | Software sprites with display-space blending, bilinear filtering, distance-field text and rounded fills. Z-buffered meshes, retained instances, insets, sky, directional and ambient lighting |
| `texture.goose`, `png.goose`, `jpeg.goose` | KTX2, GTEX v2, PNG including Adam7, sequential and progressive JPEG, PNG encoding and pixel comparisons |
| `texture_recipe.goose`, `resize.goose` | GTEX v3 graph validation, Lanczos3 resampling, filters and mip generation |
| `asset_data.goose`, `geometry.goose`, `mesh_json.goose`, `mesh_format.goose` | Shared asset pools, streaming JSON channels, checked PMSH record layouts and decompression |
| `asset_graph.goose`, `scene_assets.goose`, `mesh_pack.goose`, `deflate.goose` | Shipping dependencies, prefetch order, mesh encoding and bounded zlib compression |
| `instance_recipe.goose`, `rig.goose` & `rig_json.goose` | Seeded instance graphs, skeleton and clip data |
| `assets.goose` & `gltf.goose` | `catalog.json` loader, material loader, checkout linter (`pen check`), and glTF 2.0 / GLB importer (`pen gltf`, `pen import-scene`) |
| `devices.goose` | Gamepad slots, buttons and sticks, radial dead zones, haptic commands, touch slots, pointer emulation, pan and pinch |
| `script.goose`, `recording.goose` & `edits.goose` | Scripted input parser/stepper (`wait`, `key`, `down`, `up`, `type`, `compose`, `commit`, `motion`, `pad`, `touch`, `lift`, `move`, `glide`, `click`, `drag`, `wheel`, `shot`, `save`, `load`, `rewind`, `pause`, `resume`, `tune`, `console`, `ui`, `game`, `quit`), `.penrec` v1 binary recording codec, and rewind timeline |
| `codegen.goose` | Protocol code generator reading `protocol/schema.json` with `--check` freshness verification |
| `math_ext.goose` & `sha256.goose` | Pure-Goose math/3D linear algebra (zero external `libm` imports) and SHA-256 / FNV-1a hashing |

## Verified results

The interpreter chooses deterministic results for relaxed SIMD, including saturated conversions, bit selection and separately rounded multiply and add. Other engines may choose different results for ambiguous inputs. The `--sessions` suite compares four input rows per instruction for all 256 standard and relaxed SIMD instructions against V8, masking unspecified NaN payload bits and avoiding ambiguous relaxed cases.

Install Node.js 24 for the SIMD and session transport tests, WABT (`wat2wasm`) for the service fixture and the Rust `wasm32-unknown-unknown` target for the example guest. Run the end-to-end suite with `just test-pen-goose` or run the standalone checks alone after building with

```sh
python3 pen-goose/tests/test_pen_goose.py
```

The Linux x86-64 suite checks two 40-frame scripted input digests from Rust Pen, including queued releases, Unicode text, pointer interpolation, gamepad disconnects and multi-touch gestures. When Rust Pen is available, the suite also compares 20 example input and output packets and the final snapshot. Other checks cover service answers, noise, kernel contexts, guest tests, mods, visual scenarios, recording and replay across rewinds and loads, glTF import and generated constants.

To compare built games, pass one or both checkout paths. Add `--aot` to compare the compiled guest worker against Rust Pen. The test copies each guest and its assets into a temporary bundle, prints the executable and guest hashes, then checks every input and output file and the final snapshot. The tested revisions in [CONTINUE.md](../CONTINUE.md#goose-host-on-pr-5) matched all 120 scripted Gdev frames and 10 Wchair frames.

```sh
python3 pen-goose/tests/compare_games.py --rust-pen ~/.local/bin/pen --gdev ../gdev --wchair ../wchair
```

## Guest benchmarks

Use the same game and script for comparisons. The commands below measure guest execution without rendering. Pass `--aot` for compiled Linux gameplay. Use `--compare` several times to take each metric's lowest baseline.

```sh
pen-goose/out/pen bench --game "$GAME" --frames 600 --runs 3 --json > base.json
pen-goose/out/pen bench --game "$GAME" --frames 600 --runs 3 --compare base.json
```

The JSON matches Rust Pen's format 1. The host loads the module once, starts a new session for each run, excludes 120 warm-up frames from frame timings and measures a snapshot every 30 frames. Each metric retains its best run. A regression must exceed both 0.005 ms and its percentage threshold. Median and mean frame times allow 10%, the 95th percentile and median snapshot allow 20%, and load time allows 25%. `--threshold PERCENT` sets a common limit. Comparison diagnostics go to stderr, leaving JSON on stdout even if the command fails on a regression.

## Frame hashes and retained scenes

Render packets must provide valid camera, lighting, fog, exposure and color settings even when a post effect is off. For instance, the light direction must be nonzero, fog height and noise scale must be positive, and the low exposure percentile must be below the high one. See the [Rust example guest](../examples/rust-guest/src/lib.rs) for a complete header.

On a structural rejection Pen reports the field path, absolute lane, expected value and actual value. For example, a nonfinite blue channel in the clear color is reported at `header.clear.b`, lane 54. The diagnostic walk runs only after a packet fails validation.

A guest can include one private extension with tag 0. Its payload is a UTF-8 byte per lane encoding `{"version":1,"entries":[{"first":52,"end":56,"object":"sky"}]}`. Each entry covers a half-open range of absolute lanes before the extension block and supplies an object, system or source span. The source fields are `file`, `start` and `end` with UTF-8 byte offsets. Ranges must be sorted, disjoint and nonempty. The host rejects malformed metadata and uses only the current packet for attribution. The schema limits the payload to 16,384 bytes, 64 entries and 256 UTF-8 bytes per label.

When a game sends extension sections, `packets` also writes `extensions.jsonl`. The host reads `protocol.sections` and `protocol.events` from the game's `pen.json`, in field declaration order. It decodes typed sections into records, emits unknown or mismatched sections as numeric lanes, and omits engine provenance. Use `--script "game=Jump,1.25,1"` for a declared event or `game=12,1.25,1` for a numeric tag. A shorter capture removes previous numbered packet files and the old section log.


`packets DIR` writes the exact input and output packets. Each line in `hashes.txt` contains the frame index, input SHA-256, output SHA-256 and the simulation's FNV-1a hash. For an ordinary frame the last value hashes the packet with kernel requests removed and exposure cuts cleared. For a retained frame it hashes the resolved scene in schema order. A reset and a delta with the same result can have different packet bytes and identical simulation hashes. Inspecting a single `.f32` file can only give the packet hash, since the earlier updates are unavailable.

The first retained frame of a new instance requires a reset. The host checks the entire edit before changing the published scene. It inserts the retained draws in order at `retained_after`, breaking ties by the full 32-bit identity. An invalid edit leaves the previous picture and identities available. The next request in a development session reports that the frame was rejected.

## Saves and scenes

A live native session resumes a compatible `quicksave.bin` from the data directory. Otherwise it starts a new world and prefers the player's `main.scene` over the bundled scene. Game-requested writes use stamped GDEVSAVE v2, retain up to eight ancestor identifiers and rotate five copies in `backups/`. Scripted `save=FILE` snapshots remain v1. Both formats work with `inspect` and `load=FILE`. The standalone host preserves an unrecognized local version before replacing it.

Games with a scene export can checkpoint up to 200 edits. Undo and redo restore the current simulation snapshot in a fresh guest, apply the chosen scene and validate a zero-time frame before switching. A failed scene load leaves the running guest intact. New checkpoints discard later edits after an undo. Rewind and replay recover the edit cursor and redo history. Recordings embed successful loads so replay can run without the original player files.

Accepted scene and save loads are embedded in recordings. Playback reads the recorded state and leaves the player's saves untouched.

## Replaying a session

Use `--script` for inline input and repeat `--script-file FILE` to append more steps in file order. Pen always runs the inline steps first. For example, these commands record a session with a rewind, then play the first 60 frames.

```sh
pen-goose/out/pen run --game "$GAME" --headless --script 'wait=120 rewind=30 wait=15' --record-input demo.penrec
pen-goose/out/pen run --game "$GAME" --headless --replay demo.penrec --frames 60
```

`rewind=N` goes back N frames. `replay=SECONDS` accepts a positive duration and starts at the last retained checkpoint covering that interval. Playback uses the recorded timings and embedded loads. If you rewind and then jump forward while paused, a new recording keeps every input up to the new cursor.

With no script or explicit frame limit, a headless replay exits at the end of the file and a windowed replay pauses there. Set `--frames` above the recording length to continue with live input. Use a script during playback to take screenshots or control the timeline.

## Bug reports and paused stepping

In the desktop player, press F11 to toggle borderless fullscreen. Hold Ctrl and Shift with P to pause or resume, period to step forward, comma to step back, R to replay the last five seconds, or B to write a bug report.

A script can use `pause step=3 report=trace.penbug resume` to capture a precise boundary. A bare `report` uses the reports directory under `--data DIR` or the platform data directory. Each ustar file contains a session summary, renderer diagnostics, a quicksave and input since the checkpoint at or before the last 30 seconds. The headless host records its own diagnostics and leaves report retention to the caller.

The native summary identifies the game, schema, frame and GPU adapter
when available, with up to 30 recent frame timings. `log.txt` includes
the latest 2,000 messages from the console, including compiler output
from before the session opened. A console reply can shorten a very long
diagnostic to fit one page. The report keeps the full text. Review
command arguments, local paths and game output before sharing a report.

Use `pen report trace.penbug --out unpacked` to inspect and extract it, or `pen run GAME --replay trace.penbug` to play its recording directly.

## Sending packages

Build the Linux socket device with `just pen-goose --http`. Run the following in separate terminals on the same machine. The server prints a temporary token if you omit `--token` and leave `PEN_PUSH_TOKEN` unset.

```sh
pen-goose/out/pen serve --dir ./received
pen-goose/out/pen push 127.0.0.1 --package .pen/package --token TOKEN
```

By default the listener uses 127.0.0.1 on port 7811 and installs under the Pen data directory in `pushed`. Use `--listen ADDRESS:PORT` to change the listener and `--name NAME` to override the game's name. Either end can use `PEN_PUSH_TOKEN`. Use a trusted network and a dedicated destination directory. The transfer includes the token in plaintext.

Goose and Rust exchange version 1 manifests and request only files whose contents changed. The receiver checks the staged files before replacing the package and keeps local saves for recognized Pen packages. Pushes use the protocol's 16 MiB manifest and 8 GiB package limits. The Linux launcher uses GNU find and dd for file modes and ranged reads.

To play a transferred game on the receiver, build with `--http` and add `--desktop` for a window. Start the receiver with `--allow-run` and use one of the package entries as the value of `--run`.

```sh
pen-goose/out/pen serve --dir ./received --allow-run
pen-goose/out/pen push 127.0.0.1 --package .pen/package --token TOKEN --run play
```

The receiver starts its own player with access to the installed package. The entries `play`, a named copy of `play`, `pen` and `game/game.wasm` select the packaged game. Use `--run game.wasm` for a loose bundle. Each layout needs an asset catalog. The receiver interprets the guest Wasm and never launches a transferred native program, script or AOT library. It uses the installed SDL device when a display is available. Otherwise it plays headlessly. Linux needs `setsid` to manage each player's lifetime.

A replacement stops the previous player for that name once the transfer and digest checks pass. Other games keep running. Stopping the receiver stops the players it started. Without `--allow-run`, the receiver declines launch requests before staging the files.

## Live developer tools

### The checkout’s console

```sh
pen-goose/out/pen dev --project DIR --overlay
pen-goose/out/pen run --project DIR --gpu --overlay \
  --script 'wait=2 overlay-shot=console' --shots pictures --shot game.png
pen-goose/out/pen compile --devtools --project DIR
```

Set `compiler.devtools` in `pen.json` to an entry the selected Wasm plugin understands. When omitted, Pen checks `devtools/main.sq` and then `src/devtools/main.sq`. The plugin builds `.pen/runtime/devtools.wasm` with the checkout’s normal settings. Native `dev` watches this entry separately. It validates a new build with the console’s own checkpoint and restores the previous build if necessary. Windowed sessions save that checkpoint in `.pen/devtools.state`.

Use the backquote key in a window, `--overlay` or `PEN_OVERLAY=1` to open the console. In scripts, `overlay=/COMMAND,ARGUMENT` types a command into the checkout’s console. Allow one turn for opening and another for typing. The command set belongs to that guest. `overlay-shot=NAME` and `--overlay-shot FILE.png` include its sprites. Normal shots and game saves exclude them. The built-in viewport inspector works independently of the console guest.

The console gets window events and the answers to its own developer service requests. Focused UI nodes take keyboard input, and dialogs take pointer input except during a game drag. Console frames continue during a pause. The console uses an independent VM or, with `--aot`, its own worker. This path supports live local play. Replay and network sessions do not run the console. Some developer service operations remain open.

### Inspect a viewport

Use `pen dev --project DIR --gpu` and press F8. Hover over a draw to outline it in cyan. A left click outside the console selects a draw in gold and still reaches the game. Picking uses the transformed unit cube, so the selected area may differ from the visible mesh. The panel shows draw calls per draw, selection and UI node count. The inspector also draws world axes, light ranges and visible UI bounds.

In a local GPU checkout, use `overlay=/viewport,on`, `off` or `toggle` to control visibility. The actions `outlines`, `gizmos`, `ui` and `hud` toggle individual layers. Use `clear` to clear the selection. Only overlay captures include these layers. This example saves both pictures from the same game session.

```sh
pen-goose/out/pen run --project DIR --headless --gpu --size 960x640 \
  --script 'wait=2 move=480,320 overlay=/viewport,on overlay-shot=inspect shot=game' \
  --shots pictures
```

Use `pictures 1 MATERIAL` to capture a clean image every 30 game ticks, or `pictures 0 -1` to stop and list the retained slot and frame pairs. The console supplies a material with a 1024×640 RGBA atlas. Slots 0–15 hold timeline thumbnails, oldest first in the response. `preview KIND INDEX OTHER SLOT` uses slots 16–63. For a mesh (kind 0), OTHER is its material. For a material (kind 1), OTHER is its mesh. A repeated request returns 1 once drawn. The original game texture stays unchanged. The console clock uses elapsed wall time, so polling and status text can differ between machines.

### Semantic observations

A game can publish version 1 observations as UTF-8 bytes in a numbered render extension. Capture is off until the console requests a tag. For example, run `pen remote ADDRESS semantic --text '{"op":"capture","tag":42}'`, then send `{"op":"status"}`. As in Pen, successful remote answers carry JSON as Unicode code points after the numeric header. Positions and simulation ticks are decimal strings.

Use `schema`, `objects` and `values` at a position, `diff` between two positions, and `decisions` across a range. Pages return `next` for the next request's `first`. A `watch` can pause on a change to an object or field. Seeking rebuilds observations without firing the watch. Use `unwatch` to disarm it and `{"op":"capture","tag":null}` to clear capture.

The timeline retains up to 3,600 observations and 2 MiB. Goose counts the shared schema, frame entries and compact JSON payloads in `retained_bytes`. Rust measures its own object storage, so byte totals and the eviction point under memory pressure can differ. An invalid observation is unavailable for inspection and leaves the simulation frame intact.

### Accessibility reports

Set `PEN_A11Y_DUMP=out/tree.txt` to see the native accessibility tree, including
the focused control, ranges, actions and active captions. The file starts
fresh on each run and includes a frame number only when the tree changes.
It works headlessly without an accessibility service.

Windows and macOS desktop builds bundle AccessKit C 0.24.0 with the
window device. A Windows UI Automation or macOS accessibility request
activates the tree. Pen sends a copy of the visible game controls,
console and captions when they change. Actions return through the
window event queue. Only game actions reach the game recording.
Set `PEN_A11Y=0` to skip the adapter. If the Windows Visual C++ runtime
is unavailable the game can still start, with a warning on stderr.

On an isolated Windows desktop set `PEN_TEST_WINDOWS_UIA=1` when running
`tests/test_portable.py run windows` to check a live slider through UI
Automation. This check creates a real window. The device protocol test
in `tests/test_desktop.py` runs without an assistive client.

Linux desktop builds and packages follow the session bus setting
`org.a11y.Status.IsEnabled` while a window is open. Turning on accessibility
during play publishes the current game and console through AT-SPI. Turning
it off disconnects the device. It uses `libdbus-1.so.3` and exchanges
snapshots and actions with the Goose host through a private directory.
The guest sets the next value and focus. Replays use recorded actions.

Set `PEN_A11Y_ATSPI=1` to force AT-SPI on, including in headless mode.
A headless run then paces frames at the selected rate or replay speed
so a client can interact. Set `PEN_A11Y_ATSPI=0` to skip the Linux device
or `PEN_A11Y=0` to disable desktop adapters on all three platforms.

Run `/usr/bin/python3 pen-goose/tests/test_atspi.py` with AT-SPI 2,
PyGObject, `gdbus`, `dbus-run-session` and WABT installed. The test starts
a private bus and operates a packaged game headlessly and with the SDL
dummy driver. It checks the first slider value after reconnecting.

```sh
PEN_A11Y_AUDIT=out/accessibility.txt pen-goose/out/pen run --project DIR --gpu --frames 60 --screenshot out/game.png
```

The native host checks the game’s visible UI tree and the corresponding clean frame. It checks accessible names, duplicate and hidden focus, modal dialogs, offscreen controls, target sizes and text contrast. It writes the frame number and findings only when they change. With the environment variable set, a change to the UI triggers a fresh measurement. The pixel measurement estimates the background from the median border luminance and uses the 95th percentile of interior contrast.

Use the `audit` developer operation for an on-demand check. Before the first capture it returns tree findings alone. Each request also schedules a clean capture so the next answer includes pixel measurements. The console itself stays out of these measurements.

### Remote control

Build the socket device with `just pen-goose --http`. Run the game in one terminal and the client in another. The listener accepts unauthenticated control messages, so use loopback or a trusted network.

```sh
pen-goose/out/pen run GAME --devtools-listen 127.0.0.1
pen-goose/out/pen remote 127.0.0.1 pause
pen-goose/out/pen remote 127.0.0.1 history
pen-goose/out/pen remote 127.0.0.1 step 10
pen-goose/out/pen remote 127.0.0.1 frame
pen-goose/out/pen remote 127.0.0.1 rewind 0.1
pen-goose/out/pen remote 127.0.0.1 play
```

The default port is 7812. Use `--devtools-listen 127.0.0.1:0` for an ephemeral port. Desktop sessions and Linux packages built with `--network` use the same commands. A headless game with a listener runs until exit unless you give it a turn limit with `--frames`. Paused turns poll the server without advancing the simulation.

The client accepts the schema's operation names, up to four numbers and `--text`. Use `log --follow` to keep reading log lines. The host supports frame and memory information, log messages, pause, play, step, history, rewind, seek, replay, console and tuning events, and the last 120 packet summaries after `packets 1`. Unavailable frame timings are reported as `-1`. `history` retains checkpoints covering 30 seconds of simulation, subject to frame and memory limits. After seeking, stepping uses recorded input. Playing branches at the current position. Use a live local session without scripted controls, streaming or netplay.

Use `memory` to see current and peak guest bytes, exported counters and counts of callbacks, completed guest calls and failures. As in Pen, the first query enables observation of exported counters starting with the next callback. AOT answers from the suspended guest. Sessions that retain inputs count their initial checkpoint as a callback.

For a checkout with a declared ABI 8 `main_trace` entry, `systems 1` starts live timing or reads the last interval and starts a fresh one. Use `systems 1 64` to read the next 64 rows from the same interval. `systems 0` disables the collector. Both the interpreter and `--aot` support live timing. Without instrumentation, the command returns `unavailable`.

Set `PEN_TRACE_SYSTEMS=trace.json` to trace a game that also exports `squid:allocation`. With `--aot`, Pen adds counters to a private copy before compiling the guest. This requires the compiler and is unavailable for precompiled packages. Pen writes Chrome trace events and `trace.summary.json`. Restoring a save keeps the same capture and gives the new guest its own track. Set `PEN_TRACE_LIMIT` to bound the number of events (default 1,000,000). The summary keeps counting calls, requested allocation bytes and aborted spans after the timeline fills. Live-only timing leaves allocation counts at −1.

In the interpreter, `profile 1` starts sampling, `profile 0` stops it, `profile 2` clears the samples and `profile 3` reads the status. The sample clock advances only during guest execution. `flame` returns the eight hottest functions and the caller tree. Names come from the Wasm name section, then exports, then function indices. Capture storage is bounded to 131,072 call nodes. Use `profile 2` to begin another capture when full. AOT guests return `unavailable` for `profile`.

On desktop, `audio` reports the sample rate, negotiated buffer size, voice and stream counts, underruns, and per-bus peak and RMS levels since the last read. A latency of −1 means SDL did not provide a hardware timestamp. Use `mute BUS 1` or `solo BUS 1` to change the live mix, and pass 0 to clear the setting. Bus 0 is the master. These controls leave movie soundtracks unchanged. Headless sessions and disabled devices return `unavailable`.

Use `assets KIND` for the mesh (0), material (1) or sound (2) list. Each entry gives the state, revision and name as length-prefixed Unicode code points. The inspector checks meshes and materials on demand. Sounds report unused. Use `swap KIND INDEX --text KEY` to try a file under the assets directory without editing the catalog. Omit the key to undo the swap. A new build or catalog reload clears the swaps.

`material INDEX` reads the current file. `material_set INDEX FIELD VALUE` writes to it atomically, including when paused. Fields 0–3 edit RGBA and 4–7 edit instance parameters. Existing numbers are replaced in place. A missing vector is added with defaults for the other channels. If the renderer rejects the new values, it keeps drawing with the preceding valid values while you correct the file.

Use `export --text NAME` and `import --text NAME` with the remote client to save or load game state under `.pen/exports`. Give just the file name. Pen adds `.save` when the extension is absent. Omit the export name for a timestamp. Export works with opaque guest state. On a paused live game, import steps one frame and applies the load. Recordings embed that load so replay can work without the save.

Use `shot` to capture the displayed game with its developer overlay. Use `record` once to start recording input at the displayed checkpoint and again to finish. Rewinding within the recording moves its end. Rewinding before its start closes it. These operations work while paused. The host keeps the latest 50 automatically named files under each of `.pen/shots` and `.pen/recordings`. Pass `--text PATH` for a specific file on the host. Anyone with access to the listener can request file writes within the player's file permissions.

Use `packet_diff A B` to compare two positions from `packets 1`. Each category in protocol order gets three numbers giving its size in A, its size in B and how many entries differ. Draw comparisons include retained instances and inset draws. Details use a 16 MiB circular buffer. When older details expire, summaries remain available. Use `packets 0` to stop capture and discard both.

With an Ink state adapter, `state -1` lists section keys, versions, widths and lengths. Use `state KEY OFFSET` for up to 256 lanes or `state_diff SECONDS` to compare with a checkpoint. `tuned` lists active overrides. Watches belong to the connection that installed them. Operations without a supporting device or state adapter return unavailable.

Use `presets` to list the names in `src/tunable_presets.json`. Use `preset_save --text NAME` to store every declared tunable at its live value and `preset_load --text NAME` to enqueue a set. An unknown tunable rejects the entire set. Use `bake ID` to write a live value back to its default in `src/tunables.json` or `bake` to update all overrides. Baking preserves the surrounding file formatting. Saving and baking write to the checkout or bundle served by the host.

## Netplay relay

On Linux, build the socket device with `just pen-goose --http`. Run a local room server with

```sh
pen-goose/out/pen relay --listen 127.0.0.1:7813
```

Omitting `--listen` binds all IPv4 interfaces on port 7813. Port zero selects a free port and prints it on stderr. Bracket IPv6 addresses. Native Pen peers use the PENR prefix and little-endian lengths. Browser clients connect over WebSocket to the same port and send one binary relay packet per message.

The AOT host manages room discovery, membership, routing, fragmented messages and WebSocket control frames. The native Goose device polls Linux sockets and queues partial writes. The relay supports 1,024 connections and 32 players per room, with a 65,500-byte message limit. Use a trusted network. The wire protocol is unencrypted.

### Network games

Declare the player count with `players` in the checkout's `game` object or the bundle's `game.json`. Build the socket device with `just pen-goose --network`. Include `--network` when packaging a native game for the same support in the exported player.

For a two-player loopback game run these commands in separate terminals.

```sh
pen-goose/out/pen desktop --game DIR --net 0:127.0.0.1:7820,127.0.0.1:7821
pen-goose/out/pen desktop --game DIR --net 1:127.0.0.1:7820,127.0.0.1:7821
```

With a relay at port 7813 the corresponding arguments are `--net relay:0/2@127.0.0.1:7813/demo` and `--net relay:1/2@127.0.0.1:7813/demo`. A room name may end in `#` followed by a shared unsigned integer. The token is sent in plaintext.

The host checks the game build and sends its starting checkpoint to peers that need it. Sessions merge 2 to 32 players' input in player order at 60 Hz. The default delay is two frames. A peer can predict up to eight frames, then restore and rerun the affected suffix if input arrives late. Recorded input and spectators follow the corrected frames. Peers compare packet hashes every 30 frames. Restore markers in their recordings may differ because each peer sees different arrival times. Local time travel and loading saves during play are disabled.

### Watching a game

With the same socket device, broadcast a live game or a replay and watch it from another native player running the same game.

```sh
pen-goose/out/pen desktop --game DIR --broadcast 127.0.0.1:7814
pen-goose/out/pen desktop --game DIR --spectate ws://127.0.0.1:7814
```

For headless playback use `pen run --game DIR` with these flags. Add `--network` to `pen build` to include the device in a native package. A viewer can use `--record-input` to keep a replay from its joining checkpoint. A host rewind replaces the viewer's timeline. For an uninterrupted live broadcast without recording or scripted input the host retains the latest checkpoint and the input since then.

The stream includes player input, typed text, game state and scene edits. Only broadcast where you want these shared. Use numeric IP addresses or localhost. This implementation limits a single stream message to 32 MiB. A browser export can also join as a viewer with `?spectate=ws://127.0.0.1:7814` (or `wss://...`): it opens a binary WebSocket, validates and restores the broadcaster's checkpoint, resizes its canvas to the streamed viewport, follows host rewinds, leaves browser saves untouched, and pauses cleanly when the stream ends.

## Standalone live services

`run` queues completed service replies for the next live frame. Recordings include the replies and omit kernel capability announcements. Replays use recorded input. `packets` keeps the Rust packet dumper’s deterministic input without live services. Set `PEN_KERNELS=0` to disable the isolated worker, `PEN_SERVICES_LOG=1` to log requests, or `PEN_LOCALE` to select a translation beside the game’s `text.json`.

A live game validates its startup frame before recording the initial state, including the first scene for games with an editor. The first recorded input carries preferences and asset changes. The standalone host reports the catalog and its shader and texture dependencies together. A streaming platform can deliver them over multiple frames.

On Linux a game can define first-run graphics preferences in `src/presets.json`, shipped as `game/presets.json`. This example selects two settings and leaves the other preferences at the game's defaults.

```json
{"lanes":{"samples":0,"shadows":4},"presets":{"low":{"samples":1,"shadows":512},"high":{"samples":4,"shadows":2048}}}
```

The windowed player selects a preset from the active adapter. Headless runs keep game defaults unless `PEN_GRAPHICS_TIER` is set to `auto`, `software`, `handheld`, `low`, `medium` or `high`. Missing handheld and high presets try medium before low. Software and medium fall back to low. The host sends sparse preference events in lane order and leaves the file untouched. Saved settings take precedence and replays use their recorded input.

Use `--data DIR` to choose where `preferences.json`, `engine-preferences.json`, `bindings.json` and reports are kept. The Linux default is the game directory under `$XDG_DATA_HOME` or `~/.local/share`. Loading a recording leaves settings untouched. Action remaps follow names when a game reorders them. The host reads `PEN_TEXT_SCALE`, `PEN_REDUCED_MOTION` and `PEN_COLOR_FILTER`. For example, `PEN_COLOR_FILTER=deuteranopia:0.5` applies a half-strength correction to software captures and `PEN_COLOR_FILTER=simulate-deuteranopia` previews the deficiency.

Locale lookup tries successively shorter tags and uses the language of the selected string for counts. Translation files support strings, lists and plural objects. A malformed translation leaves the base table intact. Both players use Unicode 16 display tables, Arabic presentation forms and bidirectional ordering. The service returns logical text for speech after a zero separator when display order differs. The display checks cover numeric punctuation, marks, 64 bracket pairs, paragraph boundaries, isolates, overrides and depth overflow. Goose matched Rust Pen on all 91,707 inputs from the [Unicode 16 character tests](https://www.unicode.org/Public/16.0.0/ucd/BidiCharacterTest.txt) with Pen choosing the paragraph direction. The comparison checks the displayed characters and first direction. It does not test forced base directions or internal embedding levels. Regenerate the checked-in tables with `python3.14 pen-goose/tools/unicode_tables.py`. The Unicode data license is in [LICENSE-UNICODE](LICENSE-UNICODE).

Packaged native games can include a reports endpoint. The reporting service reads and writes player consent in `reports/consent.json` under the data directory. Bit 1 allows crash reports and bit 2 allows performance reports. With performance consent, the host queues a frame timing summary at the end of live play and keeps the newest 20 reports. Developer sessions, replays and bundles without a valid endpoint leave the queue untouched. The shipping player writes local error reports under `crashes/`, retaining 20. It includes the last 30 frame durations and queues a copy only with crash consent. Use `PEN_CRASH_TEST=2 ./play --headless --frames 3` in a disposable package to exercise the diagnostic exit after two frames. This stops the session with status 101. Native process faults and backtraces remain uncovered.

At the next launch of a native package, the player starts a Goose worker for consented reports. The worker takes a snapshot of the queue before play, checks consent again before each transfer and uses the system curl. On Windows and macOS the launcher passes the approved bytes over a pipe to curl on PATH. The tool receives no path to the queue. Each request carries the game name and report kind. It removes successfully posted files and stops at the first failure. Set `PEN_REPORTS=off` to disable delivery while keeping local reports. No delivery takes place on replay or when spectating.

Browser clipboard access follows page permissions. Copy and paste complete asynchronously. Denied requests return unavailable and the player discards stale replies after a session reset. Process manifests can be inspected. Guest process execution remains open.

### Steam on Linux

To enable Steamworks, supply the platform's redistributable beside the window device. Pen does not distribute the SDK.

| Target | Library | Directory |
|---|---|---|
| Linux | `libsteam_api.so` | Beside `pen-window` or `pen-window-gpu`, or on the library path |
| Windows | `steam_api64.dll` | Beside the packaged executable |
| macOS | `libsteam_api.dylib` | Inside the application in `Contents/MacOS` |

Launching with matching `SteamAppId` and `SteamGameId` values enables it. For development, set `SteamAppId` to your own ID and `PEN_STEAM=1`. For a development launch with Steam enabled, the device also accepts a matching `steam_appid.txt` in its working directory. Conflicting IDs disable integration. Set `PEN_STEAM=0` to disable it. The device skips app 480. Missing libraries, an incompatible API or a failed connection leave the game playable and return `Unavailable`.

Set `PEN_STEAM_APP_ID` to your own ID to ask Steam to relaunch the desktop game when needed. This runs before opening a display in a package, or during development with `PEN_STEAM=1` or `PEN_STEAM_DEBUG`. Headless play skips the check.

`PEN_STEAM_DEBUG` enables Steam diagnostics. Separate commands with spaces, commas or newlines. The device validates the full list and runs it once after the player's stats arrive or two seconds have elapsed. Use `list`, `show=NAME` and `overlay` to inspect state. **The following commands change Steam data**.

- `unlock=NAME` and `clear=NAME` change an achievement.
- `stat=NAME=INT`, `statf=NAME=FLOAT` and `add=NAME=INT` set or increment stats.
- `reset` clears all stats and achievements for the player in this game.
- `cloud` lists files and checks whether cloud storage is enabled. If enabled it writes, reads back and deletes `pen-cloud-check.txt`. It skips the write when the file already exists.

The device supports achievements, integer and float stats, rich presence, status, action sets, glyph paths and the binding panel. Set `PEN_STEAM_INPUT_MANIFEST` to an absolute path for local input bindings. Declare actions through Pen's input service. The names `Move.x` and `Move.y` can read an analog action called `Move`. The strongest reading per axis is combined with local input, and only changes are recorded. An overlay activation sends a focus loss. Headless playback uses recorded answers and actions without a client.

Workshop requests use the same Steam service. Items are decimal strings so IDs survive the numeric packet format. Listing items asks Steam to download missing subscriptions. Using an installed item validates its `main.scene` before atomically replacing the player's scene. The guest must load the new scene separately. Publishing stages a private copy of the saved scene under `/var/tmp` until submission completes. Creation, submission and subscription replies arrive in later input frames. The device accepts up to 64 outstanding Workshop requests. Recorded play never repeats these operations.

## Scope and limitations

Software rendering is the default. Each software draw reuses up to 65,536 transformed vertices. The cache is local to the draw so changes to the camera, lighting, material and geometry take effect immediately. The fallback recognizes common sprite shader patterns, including red-channel distance fields. Linux builds with `--ray-query` can use hardware traversal on supported Vulkan devices. Steam support has been exercised against a local SDK fixture only. Desktop play uses a separate native Goose device. The Linux development launcher uses Bash to start external compilers. None of the players link the Rust Pen crates.
