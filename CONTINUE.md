# Continue the owned-storage migration

## Current status

The native CLI and player, language adapter and browser host live under
`pen-goose/`. See [the build steps](README.md#development). Squid checkouts
keep their existing `plugins.squid.run.squidc` grant. The direct Goose adapter
uses the compiler's project service. Checkout tools and native tests now
declare executables, as shown in [testing](docs/testing.md#library-checkouts-and-native-references).
Older workspace and compiler-plugin build commands below record past candidates.


Native `PEN_PROFILE_FRAMES` reports median and p95 timings for frame phases,
synchronous submissions and individual GPU passes. See
[the profiling notes](pen-goose/README.md)
and `check_profile` in `pen-goose/tests/test_gpu.py`. Rebuild both the player
and native GPU device together when changing the private timing packet.

Pen's interpreter lowers each guest function to 64-bit register words on its
first call (`wasm_reg.goose`) and runs them in one dispatch loop
(`wasm_run.goose`). Instructions without a register form still run on the
stack interpreter in `wasm_vm.goose`, one at a time. The build uses
goosew v2026.6-40 and wtime v0.18.64. On a
4-core Xeon the median interpreted frame fell from 3.71 to 1.11 ms in Gdev
and from 85.3 to 12.4 ms in Wchair. A compiled frame takes 0.07 ms in Gdev
and 0.49 ms in Wchair, pipe exchange included. Packets are byte-identical
over 240 frames in each. See the two source rules in the
[compilation notes](pen-goose/README.md#compilation-pipeline) before adding
owned returns or closures.

Goose Pen 0.2.4 synchronizes the desktop viewport, input and render
targets when a display choice succeeds or is restored. In Wchair under
Xvfb with wgpu Vulkan, the screenshots and recorded input changed from
1280×720 to 1600×900 after Apply and restarted at 1600×900. The SDL and
GPU display tests cover restore, explicit size, invalid requests and replay.

Goose Pen 0.2.3 adds live lighting selection through the existing
preference events. See [the Goose guide](pen-goose/README.md#experimental-lighting-on-native-wgpu).
On a GeForce RTX 4080 SUPER with wgpu Vulkan, Wchair switched through
all four Ultra lighting and denoising combinations in 775 frames with
zero rejections. A fresh process restored both selections, then switched
back with pointer clicks. The menu binding is opt-in. The browser and
packet layout are unchanged.

The v0.2.1 tag was withheld from publication after the guest growth
test exposed insufficient room in the native host's allocation regions.
The v0.2.2 host reserves 288 GiB of sparse virtual address space. The
extracted Linux CLI and player now retain guest data up to 256 MiB and
reject the next page. The release workflow checks both executables.

Goose Pen 0.2.2 adds local Squid spark execution via the plugin and an
opt-in Vulkan RayDenoiser path. See [the Goose guide](pen-goose/README.md)
for compiler pairing, model provenance and verification. The local Linux
archive passed the starter, native and web exports and all 85 Wchair
tests. On a GeForce RTX 4080 SUPER, two 909-frame 720p cistern runs with
the filter off and on both ended at guest hash `83d30f215927fb45` with
zero rejected frames. Other devices remain unverified.

The optional `PEN_SURFELS=1` path uses WGSL via wgpu-native. It switches
Ultra from dynamic probes to traced indirect lighting and a Gaussian
surface cache. The GPU suite passed 67 checks. The standalone
`pen-goose/tests/surface_cache.py` verified blending, plane and backface
rejection and reset. In a separate pair of 909-frame runs on the same
GPU and scene, both modes retained the guest hash above. Median frame
time during Ultra (frames 695–873) rose from 21.3 ms with probes to
32.9 ms with traced GI and the Gaussian cache. Keep this opt-in.

HDR review captures (15 December 2026) reproduced a short readback
row on a 1920-wide RGBA16F frame. The GPU now converts HDR copies to
8-bit sRGB before PNG readback. The headless RTX 4080 SUPER test covers
extended sRGB, scRGB, HDR10 and padded rows. The local release host
(SHA-256 `db6d9c5b8c334b5efca9ec89bf9caa3640db2b120ece99b996118fe75a457134`,
including local display and migration edits) passed Wchair review playback
at 1920 × 1080. Gdev's generated `pen/protocol.sq` still reports stale.

Native display checks on KDE Wayland (14 December 2026) reproduced a
1280 × 720 frame after applying 1920 × 1080 in Wchair. The window can
resize synchronously without a winit resize event. The session now
reconciles the surface before encoding input. Restore waits for a mapped
monitor and Wayland fullscreen uses the compositor's desktop mode.
The local release host (SHA-256
`74c42331ed83a4895ba7d9a9864174baa38b00ec52268c63b4a1b0062e7357d1`)
captured 1920 × 1080 after applying and on restart, then 2540 × 1400
fullscreen and 1280 × 720 after returning to windowed mode. Verified
the Display hover and calibration clicks in the captured frames.

Regenerate `protocol_render.sq` together with the Ink adapter update.
UI, services, buses and probes project by index. The UI text writer
appends directly to the destination. The header and UI rows use grouped
stores. Schema, packet order, ABI 8 and session protocol 2 are unchanged.

Ultra now traces at internal scene resolution, reducing the grid when
the specular reservoir exceeds the device binding limit. Lower tiers keep
their existing grids. On the RTX 4080 SUPER, two 872-frame Wchair gate
runs at 1080p went from 91–94 to 66–68 fps. At 720p the standard deviation
of luma changes between stationary wheelchair captures fell from 1.26
to 0.56 levels in the lit crop. The isolated host built on 4ff68ff
(SHA-256 `16b53f618730b17e4ee7d021a09029e13f5b0658a50f3824064dc8000df815c2`)
passed both grid tests and all eight wired pipeline tests.

Use `PEN_FRAME_TIMES=1` for [host submission timings](docs/render-performance.md#reading-the-live-diagnostics).
The `submission` line separates scene preparation, command recording,
encoder finish and queue submission without enabling GPU timestamps.
It also reports mesh draws replayed from shadow bundles (`shadow_reused`)
and those recorded into new bundles (`shadow_recorded`).

Use `PEN_GPU_TIMES=1` for current draw counts and the latest asynchronously
read GPU pass times on timestamp-capable devices. Samples can repeat.
Leave it unset for frame pacing measurements since timestamps limit overlap.
The same output includes fixed GPU instance slots (resident), full culling
input bytes (cull_input) and host writes (cull_upload). Batch data, active
view planes and indirect draw templates persist between dispatches. Instance
uploads exclude the padding between GPU and CPU batches.
Retained GPU slots now survive changes to the immediate prefix. Small
batches can include both immediate and retained draws. DDGI shares wrapped
grid coordinates across each pixel's eight probe samples. Forward lighting
samples two hardware-filtered tiles per corner in the BRDF atlas. Use
[Pen's shader includes](docs/materials.md#using-pen-lighting-in-custom-shaders)
when updating games with copied lighting code. Wchair uses the shared
lights, environment and surface modules with its own shadows.

`cluster_input` and `cluster_upload` compare the full tile ranges and light
indices with the bytes actually sent. Unchanged tile coverage keeps the
lists. With up to 64 lights, tiles with the same membership share one
ordered list. `cluster_input` includes cached lists kept for reuse.
Larger sets use independent lists for each tile.
`tlas_input` and `tlas_upload` measure traversal records on frames
that update the ray scene, excluding driver acceleration structure builds.
Material changes update those records without rebuilding a static hardware
hierarchy. These changes preserve ABI 8 and session protocol 2.

GPU timing now separates DDGI trace, blend, borders, relocation and
packing from `scene`. The counters `probes`, `rays` and `scroll_in` count
refreshed cells, primary rays and newly exposed cells across cascades.
`transformed` counts TLAS instances needing new bounds and inverses.

Live DDGI keeps integer-cell shifts of explicit grids. Ink's
`render.follow_probe_center` aligns movement relative to the starting
grid. Fractional shifts or changed dimensions or spacing rebuild it.
After 12 full frames, the renderer schedules a quarter of the grid plus
a quarter of the cells still settling. It prioritizes the camera frustum,
edited geometry and local lights. New slices and cells eight frames old
can exceed that budget. This is a deterministic ray budget. It keeps
authored spacing and varies the density of updates. Standalone
`DdgiVolume::update` still refreshes every probe.

Materials can share one patched texture via [fieldSource](docs/materials.md#sharing-a-field).
Wchair now sends a single sight field and needs a host with this support.
The packet layout, ABI 8 and session protocol 2 are unchanged.

Pen now uses wtime-aot v0.10.0. Update the compiler with
`just install-wtime-aot` when switching to this Pen build, or set
`PEN_WTIME_AOT_BIN` to the new binary. Linux x64 can select the faster
baseline compiler with `PEN_WTIME_AOT_BASELINE=1`. Its cached images are
separate from fully optimized builds. The x64 release binary
`b00a28aa1509c295afb674f14370bfed26fb0152d2626dbf28bd494312a20d8d`
matched all 1,200 tutorial input and output packet hashes for Gdev Wasm
`1112cfcb755f908bcc7827d663cc96642286e755cabc981c9e8e35ff1b734e45`.

For opt-in online optimization on Linux x64, build the `wtime_tier` cdylib
example in the Wtime AOT host checkout and point `PEN_WTIME_AOT_TIER_LIB`
at the trusted `libwtime_tier.so`. Set `PEN_WTIME_AOT_TIER_TRACE=1` to see
promotions during a long-lived game call. Omit the baseline and prebuilt
library overrides. This mode compiles in process on every module load.
Unsupported modules use the regular compiler. Keep the cached compiler
as the default for warm loads and steady-state speed.

Pen binary `52fcf4431a101fb38774fdb46bd750f7fc02759cec0a7e944446ef8962f6f0b3`
with tier library `91139a0c002993a161f9eb42722b15d6b6bd8ea327332b2a2f8d95f9b2642071`
promoted 832 functions in the tutorial above. All 1,200 input and frame
packet hashes matched the ordinary compiler. Repeating with Gdev Wasm
`0f2fa2693482a2d18f3a9f074119640f8c46a8f187bcb56b0a0ba0916adbbd49`
matched again with 826 promotions.

Native ABI 8 guests importing `squid:par::dispatch` use Wasmtime, including
precompiled packages. The AOT adapter does not wire up that worker entry point.
Independent pure `<~` expressions can run on a reusable pool of isolated
instances. Pen samples local and worker wall time per guest, slot and
transfer size class. Automatic dispatch first checks whether perfect load
balancing could save more than the estimated transfer and dispatch cost.
A cold replica pool needs two local samples, an available warm pool one.
Pen reserves available lanes and backs off for 16 local runs after two misses.
Set
`SQUID_THREADS=1` for serial or 2–32 to request a specific pool size.
Fuel, sandbox limits, controlled guests, tracing, profiling and more than
16 MiB of replicated linear memory select the compiler's serial helper.
So do guests compiled before Squid PR 263: Pen reads only the transfer layout
that Squid emits since then (tag `0x5312`), where a handle holds the byte
place of its owner entry.
Session protocol 2 and copied host packets are unchanged.

With both workers sharing a busy logical CPU and the caller free on
other cores, five paired Ink `incremental-group_hashes` runs at 8,192 rows
measured 5.03 ms before and 3.45 ms after (median of medians). The serial
reference was 3.10 ms. With the caller pinned during a concurrent build,
the same size regressed from 6.71 ms to 8.91 ms. A repeat with the caller
pinned after that build measured 6.54 ms before and 4.93 ms after.
Unrestricted speedups remain unproven. All runs used the Wasm hash below.
Pen CLI `10a02229519ed077cae5dd06cbf0e861dfc810e36179b022b8a1c1daa8382967`
reproduced 120 Gdev packets with game Wasm
`f3d02a87c31b91298278aa6ec765b7dc822b6b64165787fa171ba36db5ea44b7`.
The optional tracing fixture still requires a `squid:allocation` export.

Squid compiler SHA-256 `ee58b044e9c417bb25b2e17bb19fd3f19c0598b81e51ad38abbc221266c799ca`
adds a transfer layout to pure batch descriptors. The host resolves flat
captures and copies their union, including the owner records, into each
replica. Indirect storage requires the full input image. Only the assigned
result slots return. Missing or invalid layouts select serial execution.

For Ink’s `incremental-group_hashes` with 8,192 rows, input fell from
524,288 to 32,852 bytes per worker and the host read back 16 bytes across
two workers. Five paired runs measured median process CPU time of
3.58 ms before and 3.50 ms after. System load made wall times inconclusive.
Wasm SHA-256 `a4019a3a58d3f1ae621eceeb685a612bf2a095a75b4b96a49b6348ed26e13859`.
Pen CLI `a218f5736821e4fc9d99b3b26f0b1fcea573e3bc24587ebb259bf3f7088a5c38`
reproduced 120 Gdev output packets byte for byte. Browser support is separate.

MSAA stays centred during camera motion. The ray tracer adjusts depth
to the centre of each reduced-resolution ray, and ReSTIR GI now measures
directions from the same origin it traced from. Limiting the contribution
of a reused path reduces flashes at the cost of some bounce brightness.

In the nighttime Gdev colony replay at 1600×900 on the RTX 4080 SUPER
(Ultra, FSR Quality, 4× MSAA), the camera alternated between two adjacent
angles. Comparing each frame with the same angle two frames earlier,
the gym's mean largest RGB channel change fell from 3.72 to 3.09 levels
and the 99th percentile from 57 to 50. At native resolution the latter
fell from 37 to 29. Neon trim still shows some variation. Thirteen focused
GPU and renderer checks passed, including starts and stops in an
orthographic camera with unchanged edge coverage.

With four camera sweeps per build (1,680 moving frames each), median
frame time rose from 3.05 to 3.73 ms under heavy system load. Guest time
also increased. Six separate GPU diagnostic samples per build had medians
of 3.23 and 3.11 ms. These measurements do not establish a speedup.

A missing primary surface now contributes zero reflection occlusion in
material mode. This prevents the half-resolution filter from darkening
small objects. In a saved mining scene with Ultra, FSR Quality and 4× MSAA
at 1600×900 and 144 Hz on the RTX 4080 SUPER, 58 of 90 brick samples fell
below mean RGB 120 before the change and none after (15 patches of 7×7
pixels across six frames). All three ray-tracing GPU tests passed.

## Browser loading (13 December 2026)

With `onDemandAssets`, pass catalog mesh material keys in `preloadMeshMaterials`
and their preview shader keys in `preloadInsetShaders` to prepare expensive
pipelines at startup. Meshes and textures still load on demand. The wgpu 30
adapter in `shader/browser.rs` relies on one pipeline per loader job. Run
`crates/pen-web/tests/pacing.mjs` after backend changes.

The browser now admits one streamed or built-in render pipeline per repaint
and up to three in flight. Its instance recipe evaluator yields to the page
after about 3 ms, checking between batches. A backend can still delay a
repaint for the duration of a single GPU compile. Measure event-loop timers
and repaint gaps separately, with the same driver cache settings.

In paired Chromium 158 runs at 1600×900 under heavy CPU contention,
Gnorp (me@09633b0) went from 1 to 105 canvas acquisitions between
title grass download and upload, with identical GPU buffer bytes. The
longest main-thread task in that interval fell from 3,153 to 560 ms.
Time to data-ready rose from 18.5 to 22.7 seconds. These timings depend
on system load and include work unrelated to grass.

Before startup pacing, in 1600×900 headless runs from me@8179568, the
longest gap between `data-frame` updates at the tutorial reveal dropped from
776 to 60 ms in Chromium 158 and 12,371 to 67 ms in Firefox 159 with the
NVIDIA disk cache disabled for Firefox. The first menu capture moved from
5.7 to 7.9 s and 8.5 to 16.1 s respectively. These are individual runs with
periodic screenshots and identical game Wasm. Startup varies with driver caches.

## Earlier rendering measurements

The renderer now honours the requested MSAA count during temporal upscaling.
Forcing one sample had bypassed the centred MSAA path below native resolution.
On the RTX 4080 SUPER, the first frame of repeated identical camera cuts
at Quality scale changed by 172 levels on a test edge before the fix and
at most one after. The Gdev Ultra + FSR Quality colony captures showed
clearer grass, moving bricks and roof trim. Four samples cost more bandwidth.
The single-sample path still uses full jitter.

At a fixed camera, temporal upscaling with MSAA now centres the projection.
Ray Traced mode accumulates more diffuse samples on this stationary grid and
discards them on a sudden sun or sky change. In 24 consecutive frames of the
saved Gdev world (FSR Quality, 4× MSAA, Ray Traced, 1600×900, 144 Hz on an
RTX 4080 SUPER), mean absolute RGB change fell from 1.65 to 0.11 at the depot
and from 2.50 to 0.42 at the rock base. An unlit stationary edge now holds
within one 8-bit level across all 32 phases at 2× upscaling.

With 4× MSAA, FSR now moves the coverage pattern by one sample spacing.
In 12 consecutive stationary Gdev gameplay frames at 1600×900 and 144 Hz on
the RTX 4080 SUPER, with FSR Quality and Ray Traced enabled, the depot's mean
absolute RGB change fell from 3.01 to 1.64 levels and the rock base's from
3.88 to 2.48. Sampling fog density at cell centres also reduced the hillside
variation in the volumetric shading mode from 5.54 to 0.05 levels. The
volumetric GPU suite passed 13 tests and the Gdev first-frame runner passed
all six checks.

FSR reconstructs each output pixel with a continuous three-tap quadratic
kernel per axis. In the fixed-camera NVIDIA colony replay, mean absolute
differences with Ray Traced enabled dropped from 1.44 to 1.22 levels per
color channel in FSR Quality and from 1.47 to 1.20 in Performance. Tracing
at the FSR input resolution further reduced these to 1.14 and 1.09, but
sustained 1600×900 Ultra and FSR Quality ran at 119–172 fps instead of 296 fps
in bounded headless runs. Those figures predate the Ultra grid change above.
Gdev Main passed all six checks with native renderer SHA-256
`4f51b944c46923adcea767655f5c1457c5249af2fe8eb41cbe5a367da4d897a7`.

Pen now discards temporal color history on lighting mode changes and includes
the projection jitter in SVGF and ReSTIR reprojection. In the native NVIDIA
Vulkan colony replay with FSR Quality, mean viewport brightness changed by
20.9 levels on the 8-bit RGB scale over the first eight samples after enabling
Ray Traced. It changed by 1.6 levels with the fix. Some local shimmer remains
during camera movement. All six Squid first-frame checks passed with the Gdev
`130e014` guest and the tested Pen binary (SHA-256
`9804ca1800133b9c2c4f22c776b3cb5bd8149e5783d1a73ca1ad287a73f1bd7e`).

The browser catalog prefetch limit is 32. In headless Chromium with 50 ms added
per HTTP/3 response, Gdev reached its menu in 10.7–11.3 s at 32 jobs and 10.9 s
at 256 jobs. Peak concurrent asset requests were 52 and 256, respectively.
At 50 Mbps with 80 ms added per response, 32, 48, and 64 reached the menu in
13.9, 13.9, and 13.4 s. Native uses four jobs.

`pen run --headless --no-wasm-cache` compiles the game in memory with Wasmtime
for sandboxed verification. The flag skips both native code caches; ordinary
runs still require their cache paths to be trusted. A release build from
`b301f55` plus this change (binary SHA-256
`08fd60656bad92b8ca9fbdc45fc6bf6aeacb8569d492c2e55e5b778c8577decb`)
passed Bernard's NVIDIA Vulkan screenshot smoke with `PEN_WTIME_AOT=1` and
untrusted cache paths, leaving both Wasm caches absent. The default run
rejected the same untrusted directory.

Pen `v0.1.8` (`8323b16`, Linux tools bundle published on GitHub Releases) shipped
six performance batches across `pen-render`, `pen-runtime`, `pen`, and `pen-web`
(frame staging ring, retained-scene delta slots + incremental TLAS, 1D flattened
GPU culling + diffed uniforms, prebaked 3D cloud noise + half-res linear-Z GTAO,
depth-resolve dedup + fused thin-GBuffer/velocity MRT + multi-channel SVGF +
deferred meshlets). Follow-up `main` commits clear CI/clippy failures across
native, `--no-default-features` player, Android, Windows, all four `pen-web`
`wasm32` tiers, and `plugins/squid`, consolidate shared `sort` helpers into
`pen_protocol::sort`, prune dead code, and split `wtime_aot.rs`, `main.rs`, and
`audio/mixer.rs` into focused submodules.

Web exports list their startup files in `game.json`, prune unused optional JS
glue (`structured.js`, `kernels.js`, `kernel_worker.js`), externalize heavy
optional 3D WGSL pass shaders into lazy `shaders/*.wgsl` files
(`deferred-shaders`), and load required assets alongside GPU setup. Optional
files absent from the export cause no requests. `pen build --web --web-compact`
supports optional `pen.json` `"web"` config (`mode` / `features`), auto-detects
pure-2D games (omitting `render-3d` and `audio-advanced`), caches tailored
source builds under `~/.cache/pen/web-hosts/`, and otherwise picks the tightest
prebuilt tier (`web-2d`, `web-3d`, `web-compact`, `web`). `crates/pen-web/build.sh`
uses `-Z build-std=std,panic_abort` with `-Cpanic=immediate-abort` when
`rust-src` is installed. The Linux tools bundle publishes all four prebuilt
browser hosts (`web`, `web-compact`, `web-3d`, `web-2d`).

Read `AGENTS.md` and [Squid's shared continuation](../squid-lang/CONTINUE.md). Use the
existing sibling checkouts and pinned toolchains. This is a greenfield project;
remove superseded APIs and implementations rather than keeping compatibility
paths. Commit coherent checked batches continuously to `main` and verify remote
hashes. Environment publication requires a separate explicit request.

The named-function migration now changes the Squid generator templates and test
entry discovery. Regenerated Gdev bindings and Ink's protocol fixtures preserve
Rust packet output, schema and wire layout. Ten codegen laws, eight suite laws
and both generated-output freshness checks pass. This qualifies generation and
discovery; the new compiler's full release/Main qualification remains pending.
See [the shared source-migration evidence](../squid-lang/benchmarks/evidence/qualification/2026-11-08-named-source-migration.json).
The frame evidence below qualifies its older compiler/host, not this batch.

Actual Gdev main passes one native frame with the current reviewed compiler and
rebuilt host. All six checks pass; the inspected 640×480 PNG and guest trace
match the original frame byte for byte. The
[current exact result](../squid-lang/tasks/storage-handoff-evidence/2026-10-31-migrated-frame.json)
records compiler/host/Wasm/source identities and the Mesa driver. Broader
gameplay, browser, recovery and release gates remain open. Recheck actual
integration after semantic changes.

The generated Squid is in the explicit ownership form (17 November 2026): the
packet encoders (`encode_render_views`, `encode_mesh_frame`) take their buffer
with `own`, write it with `:=` and return it; the canonical stream threads one
owned `Stream` value through a function per record; and `program.run` owns the
game's world and rebinds it round the loop (`access := execute (own access) …`),
so a game's `execute` takes the world over and returns it. The template and
`examples/bounce` hold their world as a plain field. No generated file has an `=`
store. Ten generator tests, the codec round trip (2,000 input and 2,000 render
frames), the example's seven tests and a scaffolded game's three pass; Gdev's
packets over 120 frames are byte-identical to before. See
`../squid-lang/tasks/MEMORY_MODEL.md`, "The generated encoders".

The generator now emits borrowed frame/header records, known projections and
named packet writers. Owning RenderFrame/Extension compatibility wrappers are
removed. The production `encode_render_views` bridge and canonical stream both
exercise 2,000 input and 2,000 render frames, with exact packet equality and
Rust decoding across all 23 sections. All ten generator tests pass; sibling
bindings and provenance are regenerated. Rust packet output and wire layout are
unchanged.

Bounce/new-game fixtures pass eight original entries with eleven assertions.
Readonly diagnostic rows and selector views have their original laws. Real ABI 8
session create/restore/frame/rejected-presentation/checkpoint paths pass focused
CPU tests. Copied-worker and owned-storage fixtures pass; plugins pass nineteen
unit and nine compiler integration checks. Atlas CPU tests pass. These results
do not imply full GPU/browser qualification.

`squid_host::processes::Processes` is an opt-in coordinator for trusted
ABI 8 programs whose `init` and `step` both return. The caller owns the turn
allowance, mailbox and linear-memory caps. The native test runs two isolated
guests on one thread, preserves ticket outcomes across fault and restore, and
replays admissions and applied events through the same Squid caller. Gdev's
frame loop does not start these processes automatically.

## Contracts

- Guest ABI 8 uses owned data stacks and copied numeric host packets, and
  `pen:guest/1` provides an `externref`-free ABI (`pen:guest/1::exchange`,
  `pen:main`, `pen:allocate`, standard `memory`) for non-Squid languages. Native
  and browser readers agree on both. Do not restore counted/COW/RC semantics or
  language-task support. Copied-packet host workers remain.
- Native packages are 0.1.0, compiler-plugin integration `pen:plugin@0.4.0`
  (adding `codegen` and diagnostic `fix`/`doc` fields), and locked Wasmtime
  49.0.3. `pen build --web --game DIR` exports prebuilt bundles directly, and
  `pen.json` supports `compiler.entry` / `compiler.devtools` plus `web`. Build
  matching tools; a pre-existing `pen` on PATH may differ.
- Session protocol 2 preserves explicit Snapshot/Restore. Renderer rejection
  does not roll simulation back. Retries must not advance simulation twice;
  trapped sessions may require recreation from a checkpoint.
- Encode output while invocation-local owners remain alive. No borrowed guest
  descriptor escapes through a host packet or worker. Preserve packet section
  order, retained reset/rejection, variable payloads and full-width IDs.
- Fix schema/templates and regenerate bindings; never patch generated output.
  Keep read-only array/view consumers concrete without adding copies.

## Build and verify

Build the Squid compiler in `../squid-lang` with `deno task build:compiler` (it is
written in Goose and needs clang, cmake, ninja and Python 3). Build the native
host and plugin workspace using the checked-in Rust toolchain:

```sh
cargo build --release -p pen
just plugins
```

`just install` includes broader browser/player/Steam packaging and is optional
for a native frame through `target/release/pen`. Browser integration
additionally needs `just web-host` and its Wasm/Binaryen tools.

Check protocol freshness through `just sync-protocol` and `pen codegen --check`.
Run affected codegen/host/runtime/plugin checks, plus `cargo fmt --all --check`
in both workspaces. Follow `just packets` before Cargo tests needing real packet
fixtures. Full `just check`/`just test`, browser acknowledgement/recovery and
release qualification remain pending.

From Squid, run actual Gdev main, requiring all checks and an inspected PNG:

```sh
python3 scripts/storage_handoff/run_pen.py --launch
```

Record configured compiler hello identity separately from executable SHA-256,
plus project settings and Wasm hash. Project inference overrides affect hello
identity. Rebuild the host after host/ABI changes. Keep detailed compiler and
fixture frontiers in Squid's shared record rather than duplicate histories here.

Run GPU checks headlessly and sequentially. A local Vulkan software adapter may
be used; SwiftShader paths are machine-specific conveniences. Never open desktop
windows, start Steam app 480 or accept the cargo-xwin license as part of this
work. Preserve unrelated sibling source and assets.

## Sparse worker context revisions

The shared kernel service accepts an optional extension to CTX_BEGIN for
a variable F32 context with zero chunks. After the usual 14 lanes, supply
the committed base hash (four 16-bit words) and one or more pairs of
absolute lane index and replacement F32. The base must match the epoch,
kernel, binding and length. A normal CTX_COMMIT checks the reconstructed
hash and publishes a new immutable revision. Missing bases and malformed
updates fail the control request. Resend the full context on the next
attempt. ABI 8 and session protocol 2 are unchanged.

## Goose host on PR #5

On 17 December, x64 CLI `ca51db52` used the patched Goose wtime
compiler `c78536f2` from `160d9317`. Compared with `0b556ba`, Wchair
batch CPU time fell 14% and guest CPU time fell 21%. Both games matched
main's 724-frame packet traces. Mean frame time was flat in five matched
rounds per resolution. See the [timings and controls](pen-goose/QUALIFICATION.md#batch-preparation-and-x64-arithmetic-on-17-december).

The Goose 0.2.0 candidate isolates checkout data by `game.name` and
leaves ambiguous legacy saves alone. The Linux release now packages
the Goose CLI, player, guest compiler and browser hosts alongside the
Squid Wasm plugin. The extracted archive test uses Squid `50d74c64`.
See [Linux tools archive](pen-goose/README.md#linux-tools-archive).

Build and exercise the standalone headless CLI with `just test-pen-goose`.
The [Goose notes](pen-goose/README.md) cover the toolchain and service limits.
The live service fixture drives a two-chunk context upload and a batch in
an isolated guest. It checks recorded responses and invalid packet rejection.
Run `pen-goose/tests/compare_games.py` as described in the Goose notes.
Rust Pen `35a95eee238cf5e5499e61758e8242546f15b46137707db63143c972405b4f1a`
and Goose `67492c612647e10bfd081972444300191c5f80f6946e2159ca9df1d741d7fba9`
matched all inputs, outputs and final snapshots for 20 example frames,
120 scripted Gdev frames and 10 Wchair frames. Tested Wasm SHA-256 values
were `04ccbc1d139310f06c55572772cefa319b99f06e669c9a4106b7a41e2b8daef3`
for Gdev and `4bf3d562e4d427c87bb0cb05822bd2ad381ef1de22be1772df8ccd4ddc20d3ae`
for Wchair. The example input digests cover another 80 frames with Unicode,
mouse, gamepad and multi-touch events.
The sibling Gdev
checkout at `ffc5c6d` has local changes. This branch's Rust generator
reports stale `pen/{protocol,protocol_render,lanes,extensions}.sq` there.
Use `just sync-protocol goose` to regenerate the Goose packet constants.
The Linux x64 releases used for the generator and tests were goosew
`ff1c2c8854fac062aad1005911e7b74198b1ce471d68cd40823cda22379fad75`
and wtime-aot `b00a28aa1509c295afb674f14370bfed26fb0152d2626dbf28bd494312a20d8d`.

The Rust platform experiment ended at `930756a`. PR #5 now targets a
standalone Goose host with language-specific tooling supplied by plugins.
Use `bash pen-goose/build.sh --session` for the optional transport tests.
Standalone `2511f462394edd80eb53cb6bd6ccbddc43ce8dc0abd98d496745fcacde121f77`
matched the actual native input recordings byte for byte with a settled
renderer. The example used shared settings and two 320×240 frames. Gdev
and Wchair used five 640×480 frames from a clean data directory. Playing
the Rust recordings back through Goose reproduced each live final packet
hash. This covers startup, scene capture and the initial asset notifications.

The stamped-save build `3b998828bdc1e2c2d54957c662d0020380ee7cfd101c654d12d6722998c9be2b`
matched the three live recordings again. Rust decoded and re-encoded both
Goose v2 files byte for byte.

Goose `6cc739893793c9cd7798fd02bf11a8731db71809de0c9596d516616a2b882860`
ran the unmodified Squid component
`ed03cec436b0429ed6861aa196354f1059a98bc9d4dce2d21f0aacdfd18f236a`.
The matching Rust Pen from the platform build accepted all nine generated
files with `codegen --check` in a temporary project with Gdev's protocol.
The independent reactor tests also cover stale files, post-return, invalid
paths, interface versions and a deadline.

Goose `30d04beb1f84d52df9c61888d80a9f57dd800fac1ed733cebfb0bf09a72b8f04`
built copied checkouts via the same plugin and native squidc-goose
`71a648453d6ed55733cc9bdaf3908a57a55ca9e9fb6586d349471fa68480e241`.
Gdev yielded `708c08760e503ae4a4f9de20cb53921c3bd72e72730e4cb45dcef0891055b49f`
and Wchair yielded the earlier hash. Both reproduced the modules tested
with host `a3f182d0e638f045f0a9a32b7ddcf9a8560f5e7140efbfbd7f237fbaf8e45ee5`
against Rust Pen above. All 120 and 10 frame pairs and snapshots matched.

CLI `3b9f82a5c8324e88c5e70273f9c9687c7cc64da70c3295d7f1f311bce142760c`
and player `5e97db7a2e3d18bde17da158ea3d008540780a681d3f27807d361561e5621c44`
passed the standalone suite including both compiler fixtures. A sibling
compiler rebuild (`d5fc8fbe66361e5f8e59cc860f4bab7eecac04e89a732823818aba01e7ecfe00`)
produced the same game modules. The CLI matched Rust on all 130 frames
and both snapshots. Each extracted Linux player matched the previous
Goose CLI's five-frame recording and 640×480 PNG and replayed the same
packet hash. The archive comparison does not establish GPU parity.

CLI `2a840085ff9a6db3ac14f991e16bc56c24e02be425a4c93fb27fada847dabb99`
and Linux player `14f896dd9bb29d4f331a5f3f044f9de816a27c8ce74a056bad4e0bb4542a36b3`
passed the standalone suite. All 150 frame pairs and three snapshots
matched Rust Pen. Browser player
`051039a47b2dd5a5408552f3bc0437bbf52161325880bd0b8e2c6e1cadfb90e2`
matched the native Goose first frame for Gdev and Wchair in headless
Chromium at 960×640. The Rust example matched frame five with keyboard
input. A WAV fixture produced nonzero Web Audio samples and persisted
preferences. Use `just pen-goose --web` and the browser test in
[pen-goose/README.md](pen-goose/README.md#shipping-a-browser-game).

CLI `47054e14d2cc5cc16d8c0c3738c700c5e55381e24f9dad4a79eaed6796d135b9`
and Linux player `09348bb72882b02ab1019191781e70b7c226caa5a65e497b8be51d2ed1d5435f`
passed 31 checks. With `PEN_PLUGINS` selecting the existing local component
`3e7dc1f0bcb861f667f0d0d33802bf9c9df5a3461c28acbc5725e72643ca2720`
and the `d5fc8fbe` compiler above, Goose regenerated both copied projects,
passed Rust codegen checks, reproduced both guest hashes and matched
all 130 frame pairs and snapshots. The local component is external to
this PR. The PR base component `ed03cec4` emits `panic` where this compiler
expects `@panic`. The older installed component `4742376d` lacks the render
stream bindings required by the tested Ink checkout.

Desktop and web audio checkpoint. CLI
`46637e5f7fdc85000961f15d5bc30163fbdc599db75360c76c5b16e2c0f3464f`
matched all 150 frame pairs and final snapshots. AOT player
`87fcb389573db83f408658e65ee04d0298e18b64a8366fdd2bbb42c0491f93b1`
and device `8d2cdba5ca8fdf43f9d9e81df2fbb72e7315c652b805b4dd6b8a14149dcfb19e`
passed Xvfb RGB and 90-frame input replay checks. Gdev produced 19,198
nonzero float samples in 12 frames on the SDL disk driver. Browser
`015019debf7e153de09dcc54b46c099d4ba43d61d9bf812da1ca5e48584b411c`
matched the desktop software captures for Gdev and Wchair on frame one
and the Rust example after keyboard input. See the [desktop build and
limits](pen-goose/README.md#linux-desktop). GPU and sample parity remain open.

Plugin test discovery checkpoint. CLI
`4d58317bb70fb7333fca3c8399bfceea802bc8e54f6a0773b9e41661c048a90c`
passed 32 checks, all 150 frame pairs and final snapshots (Gdev `708c0876`,
Wchair `4bf3d562`). Player
`b6beebe6daaf4acd949df3ca264d47c902b40d473af7a3b3a37a8ca8c98febb9`
passed the Xvfb check and browser
`d9613e7ea59b080be59e621272eeca2afec25821d828a3423170a909e211c931`
passed Chromium keyboard and audio checks. With plugin `3e7dc1f0` and compiler
`73731f295e441a6d7b81b721168e5526817afd1c3d85dcd6da087a96aab2a994`,
seven Gdev cases passed across hud_storage, building_kinds,
rejected/actor_and_home_ids and traps/elements. The interpreter exceeded
155 seconds on Wchair’s sustained debris test. Rust ran it in 616 ms.

Guest AOT checkpoint. Use `just pen-goose --guest-aot` and
`pen-goose/out/pen test-guest --aot --project "$GAME"` on Linux.
CLI `31c1c4bf6951b16747d502e480d3e07ac7baa897818e9818357015b83d514619`
and worker `643177602e7e01199b71a827779ef0daedca9aed1ddddcbb01927207a6cf57cd`
passed 33 checks, including invalid reports, stuck children and trap
deadlines. All 75 Wchair tests passed here and in Rust. On the first AOT
candidate (`f25a42ae`) the filtered debris run took 3.12 s including build,
against 1.59 s in Rust and an interpreter timeout after 155 s. A full
Gdev run on that candidate hit the default cumulative output budget at
module 76. The new launcher uses 4 GiB for staging and times plugin calls
individually. The full AOT rerun passed all 1,461 Gdev cases in 229
modules. Names and counts, including seven compiler rejection reasons,
matched Rust Pen `35a95eee` across two runs (122 modules plus 107 after
an outer timeout). Wchair also matched by name. The compiler session IDs
started with `eb95f4fa` for Gdev and `31e3ec4d` for Wchair.

Locale checkpoint. CLI
`6d149340f1695957752b500cb967f91bc394b5094129ba096f90c7d722c45761`
passed 34 standalone checks and matched all 150 frame pairs and snapshots.
In a separate comparison with Rust's plural and display functions, 5,643
count replies across 99 tags and 41 display strings matched. This samples
the bidi algorithm. AOT player
`253f131431df515e78b592afe73e22468f2cf4cc85300dc8338226f8e7865d0a`
passed Xvfb pixel and replay checks. Browser
`faac1d229ff1a7a533607fede2502143490da9c27da4ba87f53805ebe52cdff1`
passed keyboard, audio and a regional translation lookup in Chromium.

Checkout commands. CLI
`7f38325565bb99394c0c3683e2990d0317fe5b7f471861911916d647c2cc1b2c`
passed 35 checks including stale bundles and failed builds. The same
150 frame pairs and final snapshots matched Rust. Player `59f378e2` and
web module `0f6eaf73` passed Xvfb and Chromium. Use `run --project DIR`
to compile before play or `run --game DIR` for an existing build.

Plugin file grants. CLI
`77cbc0aebbf5e5d4f25ed2437b0e63b4809e96a96b023e17d0e078db8082ca3d`
passed the compiler and library import checks. Plugin `3e7dc1f0` with
squidc-goose `b387c16b9ac0bf6887eded660dbbe7dcf740bdccecbf55dcec571eb477b2231e`
rebuilt Wchair as `4bf3d562` and ran two frames. Gdev's hud_storage and
rejected/actor_and_home_ids passed via AOT.

Stage-0 checkpoint. CLI
`ec246c58d26397fbf45991a9fec7e3f7074db1245bb65bf62854104973008060`
passed 38 standalone checks and both Gdev smoke cases. With plugin
`3e7dc1f0` and compiler `b387c16b`, the WGSL generator fixture from
`crates/pen-plugins/tests/squid.rs` returned 10 and then 37 after editing
the input and recompiling. Node called the two Wasm exports directly.
The respective module digests were
`29325c4dfa017b9d20dfcb3f78023eb21aa0de60748d7d29cddb44a8b64be87f`
and `093d015e79a502d78f2e9d889e5bb99a95b5b822addd449af8b0aecbfd5cfff4`.
This tests separate compiler invocations. Watch mode remains open.

Compiler watch. CLI
`64f34eb769d82d388e9b3db3e79dfc151679a54f24d0d0a5d682dca2f4f078bb`
passed the compiler checks including rejection and recovery. With the same
plugin and compiler, `compile --watch --project DIR` opened a single
session. The WGSL example returned 10, 37 and 42 across edits. A separate
slow compiler fixture caught a second edit during the first rebuild.
Watch uses metadata polling. It does not reload running players.

Desktop clipboard. CLI
`34c21a76c450e3d2ebafe4fb1b68f73c2b5dc455b972fb37a1d445aa145cefb5`
passed 39 standalone checks and matched all 150 frame pairs and final
snapshots. Player
`5129c471314ec5901b7132defc200b36a16ec43228675774f8dc42e3dd62b60d`
and device
`eb23289cbe139ae36e223a808d5cdf798b83fe79b0897110209e30dbdbb9664a`
passed Xvfb after the test waited for a painted frame before focusing.
Use `--clipboard` only with trusted desktop games. Pasted text enters
recordings. Browser
`c9f939543152ba777861748fde45988f68cba9b1e457c227a14cf19b483acefa`
passed keyboard, audio and translation checks in Chromium.

Software textures. CLI
`8e373061a6dc119c6a81dee1b155aa5ed09162a9dbc0944972f567ce606a732c`
passed 40 checks and all 150 frame pairs with final snapshots. Player
`1ffa53a7794b3a0b8af1188586f7bac066504178412575bfe70cdb657f547b1b`
and browser
`7aadad2560cbed6d581c8c5e7533162660878b28b4ef8407fa94d9d1a523161d`
passed Xvfb and Chromium. At 640×480 with `wait=4 shot=frame`, mean
absolute RGB errors versus Rust
`35a95eee238cf5e5499e61758e8242546f15b46137707db63143c972405b4f1a`
were 0.00016 for the Rust example
`fd01ee508fd2cbc7536821d34681c9ee3dddf5e9691425f9537c7a0e70ed73c5`
and 0.0011 for the Gdev opening
`04ccbc1d139310f06c55572772cefa319b99f06e669c9a4106b7a41e2b8daef3`.
Both stayed within 2/255. Wchair `4bf3d562` remained at 90.88 mean error.
The software path recognizes sprite patterns, with no arbitrary WGSL.

WebGPU sprites. The Linux players at `36272b9`
passed the existing suite, 150 frame pairs, the custom WGSL tests and a
90-frame packaged GPU replay under Xvfb. With `run --gpu`, every RGB
pixel matched Rust for the two 640×480 sprite cases above. Wchair's
`--project` and `--game` images matched each other. The compiler reported
`f812d0ba1ebcc3a1e8c865c9d22afd1fc038f6d13289004e436e902678b3e451`
and produced the same `4bf3d562` guest. That checkpoint still used software meshes.

WebGPU meshes. The Linux players at `bef757b` passed
40 checks, 150 frame pairs and final snapshots, Xvfb software and GPU
replays, headless Chromium and a synthetic skin/atlas/field/filter scene.
Compare `run --gpu` with Rust via `pen-goose/tests/compare_render.py`.
At 640×480 the two opening screens above still matched every RGB pixel.
Wchair `4bf3d562` fell from 90.86 mean RGB error to 1.08. Gdev `04ccbc1d`
with `--gdev` measured 2.79 after 105 frames. All four input recordings
were byte-identical across hosts.

WebGPU scene passes. The Linux players at `d9e37ab`
add sun and local shadow maps, insets, analytic fog, sky, occlusion and
translucency. The same 640×480 comparisons measured 0.463 for Wchair and
0.666 for Gdev gameplay. Tests read back depth across two cascades and
a spotlight, and verify mipmapped scene color and nearest depth at 1×
and 4× MSAA.

Lighting and post-processing. The Linux players at `38684a6`
also pass the two-tier volume, resident probe, sky cube, transparency,
occluded overlay and display effect tests. The same 40 checks, 150 packet
pairs with final snapshots, Xvfb replays and Chromium tests passed. At
640×480 the two opening screens still match exactly. Mean absolute RGB
error was 0.312/255 for Wchair and 0.253/255 for Gdev gameplay. Respectively
6,205 and 2,086 pixels still differed by more than five levels in one channel.
These measurements use the NVIDIA Vulkan adapter and the same guest and Rust
reference identities above.

Retained scenes. The Linux players at `9e0f302`
passed 43 checks, both 90-frame Xvfb replays and headless Chromium.
A separate Rust check used `pen-protocol` and `pen-runtime/src/instances.rs`
from this tree. All 150 hashes matched, including the ten Wchair frames
that previously hashed the incoming updates. Packet files and final
snapshots also matched. At 640×480 the two opening screens still matched
every pixel. Mean absolute RGB errors were 0.312/255 on Wchair and
0.253/255 on Gdev gameplay.

Compiled gameplay. The Linux players at `77758b3`
passed 45 checks, browser playback and two 90-frame Xvfb replays. The
WebGPU package ran a precompiled guest and the interpreter reproduced its
recording, final pixels and frame hash. With `--aot`, all 150 input and
output pairs and three final snapshots matched the interpreter on the
Rust example, Wchair `4bf3d562` and Gdev `04ccbc1d`. Standalone packages
need the Goose worker and callback library, with no compiler or plugin.
Mean RGB errors versus Rust were 0.302/255 for Wchair and 0.253/255 for
Gdev gameplay. The two opening screens still matched exactly.

Benchmarks and captures. The Linux players at `8bdfea7`
passed 46 standalone checks. Both the interpreter and compiled worker
matched Rust Pen's 120 Gdev and 10 Wchair packet pairs, schema, extension
logs where present and final snapshots. Rust and Goose each read the
other's benchmark JSON. Three rotating comparisons used 240 frames and
three runs per command. Median guest time after 120 warm-up frames fell
from 0.981 to 0.559 ms on Wchair and 0.356 to 0.209 ms on scripted Gdev
with bulk packet copies. Rust measured 0.482 and 0.181 ms. SHA-256 for
the before and after timing builds using guests `4bf3d562` and `04ccbc1d`
and the Rust reference above, before documentation and CLI cleanup

```text
a6e922fa9621ec127bda49c854ce5b4eb1dea132834ada275b30e2c0abf7562e  before
a2cb04a1755f1dc337123b75285243567345f19246bb6b907fbc5fc2d7f1c9ff  after
```

Live reload. Linux players at `23cb7a9` passed 48
standalone checks including interpreted and compiled guest replacement.
In Xvfb a rejected WGSL edit preserved the previous picture until correction.
The film grain clock follows the initial validation frame and rewind moments.
An earlier CLI (`3a78e17678e773709ee1432482e4da9026dede386f888caf37c7f5c185be7de4`)
ran a 720-frame Wchair development session with plugin `3e7dc1f0` and compiler
`77099d356d69826cd6ebe0984b87524d19cc1e240b3d30655e53b88077681528`.
One rejected edit and a successful replacement at frame 133 left 587 recorded
frames. The current CLI replayed these with the compiled guest `4bf3d562`
and WebGPU. The final hash `340ae0c89f1067b9` and 320×240 PNG matched live.

Audio. The players at `2016ccf` passed stereo
device tests against Rust mixer samples. Chromium matched 4,800 Linux
samples each for a WAV and a synth mix. An offline comparison used the
Rust mixer sources at `a4c2cb5`, 48 kHz, 800 stereo frames per packet.
The Goose mixer was run on the same captured frames, using libopusfile
to supply PCM for compressed tracks. RMS error fell from 0.01399 to
below 0.00000001 for Gdev `04ccbc1d` (120 frames) and from 0.00919 to
below 0.00000001 for Wchair `4bf3d562` (10). The six individual synth
fixtures matched byte for byte. Offline runner SHA-256 digests

```text
a8b52db6f056d83350fc33d32c17db8c3274af08edb176582e9162600968ddd3  Rust reference
751a357c179d07302aa54081487a122e1f121f8b8ddd0a100914a9f9f378f749  Goose mixer
```

Streaming. The players at `cdf4792` use bounded
WAV and Opus windows. Two voices at 69.11667 s and 0.05 s in Gdev music
matched 128,000 samples from whole-file playback in Linux and Chromium.
Three alternating 80-frame trials under Xvfb with dummy audio and an
8×8 frame reduced median time from the first device poll to first output
from 652 ms to 28 ms. The player still mixes synchronously with frames.
The timing experiment used these SHA-256 digests before the final
browser integration and multi-link channel check.

```text
7489739b9d37d5c97c071ac3bbe8003929441d9cb87b8f10e89d849778166d65  music.ogg
a8761af79272d9d4d29cc97668ec1c84f087fe992ce8d6c63527df7bbd8aa6f8  two-voice guest
bdc19e996bc604938707ce5bf66f44e677d3678d17c31e6948a3caf64addc742  original player
d97bbe36943e646bf1fb7b8e50a5c8559c89659eb7d25b0d76fb8a7219f865c1  original device
29ff414e21f73449d5225bbf963a4a654b2fd30d1a89792b87dc76f7871b0329  streamed player
92495eb637b35140c01343cf73df048fa7e82b01082d2718e61c5dba706db37e  streamed device
```

Browser graphics. The [Linux candidates](pen-goose/QUALIFICATION.md) share
the Goose renderer with `build --web --gpu`. At 960×640 on frame one,
headless Chromium on the NVIDIA adapter matched Linux GPU output for
Gdev `04ccbc1d` exactly and differed by more than four levels at two pixels
for Wchair `4bf3d562`. Setting VK_DRIVER_FILES for the browser selected
SwiftShader, with mean Gdev RGB error 0.02136/255. The synthetic mesh
matched on SwiftShader with 9 MiB of texels, skinning, compute and
two chained filters. Browser input and presentation still use WebGL 2.
Both exports passed a comparison of the tar index and asset contents
with the loose files. Build an unpinned Vulkan browser run separately
from tests that pin a Linux adapter.

On Wchair frame one at 960×640, three alternating Linux runs produced
identical PNGs. Median sampled peak RSS fell from 218052 to 108528 KiB
for the AOT host and from 374788 to 317384 KiB for the GPU process.
Total CPU was comparable at 8.269 s before and 8.301 s after. The
`cdf4792` reference had pen-bin SHA-256
`96fb5a9c8f013b9a801a96d4149ad64900f7ebfe55e37f67adbaf30420ef3811`
and a separately built pen-gpu
`b9413f25d5ef3932fa395896411ef296760120615c7a1064bc81d24af1d425e9`.

Packed mesh reader. The Linux x64 CLI
`ba5f662069d64cf5e857df1157885a2ca6759470778ccad3d589f7d0772853a6`
passed 49 standalone checks, native and browser GPU tests, Xvfb package
replays, and 130 pairs of real gameplay packets with snapshots in each
execution mode. Rust-packed Gdev and Wchair passed `pen check` with 459
meshes. All 1,784,340 float lanes from the six seeded instance recipes
matched `pen-render/src/asset_store/recipe.rs` bit for bit. On the same
640×480 Vulkan comparison the packed title matched exactly. Wchair had
mean RGB error 0.308/255 and Gdev gameplay 0.253/255. The loader checks baked clusters and animation
data. Selecting geometry by screen-space error and sampling pose and morph
tracks in the renderer remain separate work.

Shipping assets. CLI `b9038bfa0c0ab985b1e627d20012b2c09788920a34461bf5f2b375374219c1fe`
packaged the same asset sets and startup order as installed Rust Pen for
Gdev (657 files including scenes.json, 33 visual resources and one sound
in the hints) and Wchair (364 files, 91 visual resources and seven sounds).
Rust `pack_mesh` on all 459 packaged meshes reproduced its output on the
original sources. The independent Rust reader had SHA-256
`93d72cbcf5d5411e23f238b17a3c7af2d3c6b070edde0e25da1315276c97a84a`.
The two shipping players launched from extracted archives. Automatic
simplification and meshlet baking remain open.
CLI `d594e9fa35c8af4667fae5d8f75a506c5b9215d0bd132ebcbf9da7512887e094`
also passed the independent packing fixture and browser suite after
allowing externally supplied bundles that require live events to ship
without startup hints. A checkout still requires a successful scene scan.

Folder builds and verification exports. CLI
`0c1f065a07825511a25c47b759f603843b5845064e176632b6723e582198d061`
passed standalone, Xvfb and Chromium checks. With the matching Squid
plugin and compiler it exported Wchair `4bf3d562` unchanged from a fresh
copy of the checkout. The named AOT folder launcher, its replay and the
loose interpreter agreed on the two-frame hash `8beef6ef1c1bbbb6` and PNG.
The live input recordings matched byte for byte. Tests cover a rejected
replacement, nested checkout paths and preserved saves.

Asset pipeline. CLI
`84d543a3a767b4c4d56e2a4a96127eb0ecf3c38791334d90ba5ca7194ed5a21f`
passed 54 local checks including a live recipe that replaced the game.
Rust and Goose restored each other's Gdev text tables. Their 41-step
check reports matched. Three alternating checks against a copied cache
took median 6.37 s before sharing digests and using 32-bit rotations,
2.96 s after and 0.71 s in Rust. Twelve atlas comparisons covered 495
sprites and 56 pages. The decoded pixels, JSON, Squid declarations and
cache keys matched. PNG compression differs. The current Linux binary
hashes are in `pen-goose/QUALIFICATION.md`.

Checkout discovery. CLI
`2dac52158c17b3892d0d40c6c77ea0b76ec5516a714553690ed96d79cefd4d7f`
ran Ink's external pack tool
`5431fb72afb4f027818e34d54051d59f1aa59f0f736b605f0e958f603c9e8ce2`.
Both CLIs exported identical trees of 262 files. With plugin `3e7dc1f0`
and current squidc-goose
`2ec0161c0108d4e2b1e8056ea7ec35a002daed6e8dc07b8de30d7fce186d8c7e`
a nested `check` reproduced Wchair `4bf3d562` and Gdev `04ccbc1d`.
The previous Goose CLI built the same Gdev bytes with that compiler.
The older `708c0876` compiler combination is recorded separately above.

Texture decoding. Against Rust image 0.25.10 and this checkout's KTX2 and
GTEX readers, 150 PNG, 80 JPEG, 3 KTX2 and 2 recipe fixtures matched across
all levels. The full standalone, SDL2, WebGPU, Chromium and packet runs
used CLI `a86a54bf392051a57c6bd9b20ac534f330007d8b7c6918ab7151304e552aaa4c`.
After adding Adam7, CLI
`fb491ce205caa31ac3a9394a03dde47f35976f69dc8b43c2d2d05a79350c2f13`
passed software and WebGPU image checks and the Chromium mesh comparison.
At 640×480 the Wchair and Gdev gameplay recordings matched, with mean
RGB errors of 0.28231 and 0.16546 out of 255. Linux negotiated BC7.
ASTC and ETC2 still need a device that exposes them.

Asset checks. CLI
`b0ae4f5987f69780391a149eaaea06e3e895eb14ef1e84550b2233bfa4dc101d`
passed 57 standalone checks, Xvfb, headless Chromium and 130 recorded
frame comparisons in each guest mode. Offline and WebGPU checks both
matched all 12 Rust severity/category/key findings on a broken checkout
and accepted the 656 Gdev and 363 Wchair files. Full WGSL module
validation requires `check --gpu`. Offline validation is structural.

State adapter. CLI
`c0afff4208fd0885eb467c9db4205faf490b85c5b95c5bd7b9f405deeb8faa2e`
passed 58 standalone checks plus desktop, browser, packet and picture
comparisons. With `ink-persist-v1`, all 100 generated migrations
(43,332 float lanes) and reports matched the Rust pen-ink reference
`4fec25891dd4e233cc541e709ffd72a425b573cbe1b6da12f92d3ffc5e3e5423`.
Divergence checks now use each bundle's catalog and state declaration.

Editing. CLI
`bd5e4cad6b9209593795785efd85c90fc44d9e5a625b33391ec9c19085b29cf6`
passed 61 standalone checks, Xvfb, headless Chromium and 130 recorded
frame comparisons per guest mode. Both modes matched Rust's 1,956-byte
recording, quicksave and scene values for 19 frames of edits and loads.
The tests also exercise refused loads, rewind and the 200-scene limit.
The desktop tests use Xvfb with `-noreset` to keep the display available
between clients. See `pen-goose/QUALIFICATION.md` for device hashes.

Guest suites. CLI
`0025e9b4491fe512833f57632a57ec2c5d85a9f078082ac092a68693455191a1`
passed 62 standalone checks, including ordered parallel module results
and checkout-owned Cargo tests. The Gdev filter `constructor_syntax`
selected the same native test in Rust and Goose. Compilation through the
language plugin still uses a serial session per entry.

Session tests. With CLI
`5f7075dbad627f3650f0b7826a1b8c30e39188891f6fafccfa8298231f8ca19f`,
64 standalone checks passed. Both execution modes reproduced Rust's 96
ticks, UI, input and saves for the isolated Gdev resume test. Its screenshot
RMSE was 0.00566. The original source fixture failed in the reference
compiler, so the driver below uses a real save. SHA-256 digests follow.

```text
2d27ae1493b4c5009182f5d557ad994b07a8f95025f72311b8a744b6c64bb15a  squidc-goose
3e7dc1f0bcb861f667f0d0d33802bf9c9df5a3461c28acbc5725e72643ca2720  squid.wasm
04ccbc1d139310f06c55572772cefa319b99f06e669c9a4106b7a41e2b8daef3  game.wasm
968f95631ccf8047ff25ff359e51a2398b182c7f442e721c362a71f4b3220558  saved.sq
```

The isolated suite runner
`dbd5bba71259567a54e027faeb4f8e0f9bc4baed6ad2224593b7ed4eba4352bd`
with launcher
`0e17ae8101d56e54aea9faa1b6e1c921b87f5f91f6d7acfecdf68020692efe72`
passed all 1,461 Gdev cases in 229 modules with four AOT workers and all 16
checkout-owned Cargo tests. The names and rejection reasons matched the
previous full run. That candidate predates the session driver.

Visual tests. CLI
`d859939e6e0ddc40d458e2a77981e633f0eb24bd2b62b373a64f23ca7540b3e8`
and launcher
`26b116d2604759cad12c866afa53dcab9d3ae1e102a3473e5f5cf520401f5b6d`
passed 64 checks. The browser, Xvfb players and both guest modes passed
the packet and replay checks. On isolated copies of the updated example
sources, Bounce matched Rust's three images and offline review page.
Citadel and Showcase matched the opening input recordings and six
failure statuses against existing goldens. The game hashes for
these scenarios are below.

```text
70b5c04cad53ea27faa609e2583769e304ee844cd080fdfb2b88cdef6e0ed613  Bounce
6490b8d1f5793a750464debff788b0ae2cdf06d9fa5a7f87d429c3cbffcae102  Citadel
f0b3b9ee8f683c707f1d8afe39f8e62b3c627d00e7771e38136d264d7a43b986  Showcase
```

On those three games, CLI
`403f025776691177636d4309ab2b5bba135df4d65798d9d707ac201b6a185871`
matched all nine Goose shots between the interpreter and AOT. Metering,
sky, terrain, water and foliage lowered mean RGB error on the opening
Citadel and Showcase shots to 4.04 and 7.21 out of 255 against fresh Rust
images. CLI
`7cc3700fc85f063eb8d7e1601ab77c66dae73179b97c8b253b54ef3a16851e5c`
also restores the initial exposure on playback. Both opening shots now
match live Goose pixels exactly from the recorded inputs. Adding
decals reduced the opening errors to 3.13 and 6.06 and Citadel's action
shot from 7.54 to 4.09. CLI
`5a7fcdd084eada4946b17c2ec869547a2a045657ae5ce76124b551c174de765c`
also rejects singular projector matrices and out-of-range opacity. Native
and Chromium agree on the multisampled decal fixture.

Area lighting and weighted transparency. CLI
`6272a0624188db92979283c7010c2c53837cd224afb4a612030769b9d6091661`
matched all 32,768 LTC lookup floats in the Rust renderer and lowered
Showcase's opening error to 5.02. Swapping the order of three transparent
surfaces gives the same pixels at 1× and 4× MSAA. The Chromium capture
matches native 4× at 75% opacity. Half opacity rounds to 74 or 75
depending on the adapter.

Temporal lighting and motion. CLI
`73a64c8123eeede6fb7e979908432963e238bf6ea9e1d11b644e3e75fa018922`
matched live and replayed pixels in both 3D opening shots. Mean RGB error
against Rust was 1.84 in Citadel and 3.63 in Showcase. Repeating a fixed
packet for 26 frames with ray tracing and DDGI disabled gave 0.35 and
0.25 respectively. Rust draws while loading assets, so the first jitter
phase depends on loading time. Goose starts the same sequence on every run.

Render scaling. CLI
`df876b30d404cadc9b4b9c446c6cef367c392c946612f768ba9ebd76a76a9329`
on the same packets at half resolution, with ray tracing, DDGI and
screen-space indirect light off, reduced RGB errors from 2.65 and 2.15 to
0.006 and 0.036 with spatial scaling. With temporal upscaling and 4× MSAA,
errors were 0.011 and 0.032. At 1× MSAA the jitter phase still affects
comparisons. With camera cuts, aligning the 32-frame sequence reduced
Citadel's sampled error to 0.0014.

Animation. CLI
`1aec74a4a9666ed50df2e61edd87b843898c53522486a47be3c659fc1ecd8a91`
passed the host and GPU suites. A separate sampler comparison against
Rust matched all 134,400 float lanes over 700 requests for a 12-joint rig.
Chromium and native WebGPU pixels matched for the posed and morphed mesh.

Visual review. Linux CLI
`57e34248890101d58fec67b4d39642cb715fa492ecd46df1e7cf179ccbd2c37c`
and the loopback device passed live and saved review tests. The saved
run reopened with its source and game unavailable. Only the selected
golden changed. Use `just pen-goose --http` and `pen test --review --last`.

Browser development. CLI
`79457c838db705a7fd23c2f388346fc3eba5246d588b7f4778b19e08e329bc50`
with `just pen-goose --http` and `just pen-goose --web` passed plugin
watch, restore refusal, live code and asset edits, tunable baking and
pixel checks in Chromium. A bad shader retained the red picture and the
next edit drew green. Xvfb also passed the native live shader test.

Cache cleanup. CLI
`695a34893df2d3d73b487e41ad4afa489db21c52f3d1157fd7337af759336241`
passed the recipe and cache suite. The cleanup test used a temporary
home with ten cache categories, a separate package store and game data.

Native package updates. CLI
`65d87db68f103f6d3f991428d3cadd3f85f251e0b194b452c17e4c04946568bf`
and player
`56a89de10b6f8f06899d2a8957e18f6ae407fca8e6637fc06020ee105c292665`
passed the standalone, session, Xvfb and Chromium suites. Rust and Goose
accepted each other's PENPATCH v1 output. For the Wchair fixture with a
small Wasm revision, each patch was 71,198 bytes for 83.6 MB. The CLI
reconstructed Rust's target byte for byte. The earlier self-update probe
used player `674b78b58cba6d7e504843d737a11f95c8c837c04f8a7f62ee8e3718c36748e9`
and matched a clean first frame (`fd19c429e825ebc3`).

Audio measurement. CLI
`8b6a2eaf977e8a9e6ccaa853512c1dd45a4ec5ca03fa13d19ba18ed3cac22f03`
with `--audio` matched Rust reports on 54 Gdev and Wchair clips. All 53
WAV and Opus outputs matched byte for byte. The two normalized wind
recipes decoded through Goose to PCM SHA-256
`27c27538189a040b5d48acde5fb469470ed03fbe150f41a886eb4b6ec7424dbb`.
Standalone, session, both SDL2 and Chromium WebGPU suites passed.

Texture encoding. CLI
`edfdc667f1777bfe77c08834e23171292f23656e185ea8c63dbf3976bb8c9d0a`
passed standalone, session and native GPU tests. All inflated RGBA and
GPU levels matched Rust in 106 synthetic and 29 Gdev/Wchair outputs.
Deflate differs and block fitting runs on one thread. In this loaded
environment the 256×256 winch brass image took 11.19 s versus 0.41 s.

Scene import. CLI
`2ad0cae9fc4d2de780a75684dde41d4ff47ac1cd5fa19e71c34a500366fa90fc`
matched all 35 JSON files from seven Gdev/Wchair meshes converted to
glTF (23,398 triangles) and decoded VAT pixels on two rigs. Checked
scene re-import, invalid input, skin, morph, materials and instances.
CLI
`5d0cd6545c3a400630b77fc3cbb2e53e61a283b7fb22b9e359f58378d17bb950`
also matched all 35 JSON files with normal maps and all 35 without.
Checked skin, morph and color replication across tangent seams,
sparse accessor overrides and rejection of duplicate indices.

Local reflections. CLI
`22f89961d5d925ce345964184e4d04102b28584072a824beb9708fcf22eecd89`
matched three Rust probe captures exactly. Checked interrupted captures,
replacement, filtering and skipped frames on Vulkan and compared a
4× MSAA capture with Chromium. Wchair mean RGB error 0.25163/255,
Gdev gameplay 0.10834. The opening and Rust example matched exactly.

Convex solids. CLI
`dbf8c6f9ba12fa1386c02214c14134be8b64b17cf52cc2dbcb9a2f95cdd6712c`
matched all three Rust slab captures. Chromium UV interpolation differed
by at most one level. The 105-frame Gdev comparison measured 0.00927
mean RGB error (17 pixels over five), Wchair 0.26266. The standalone
suite passed with a longer external timeout for Squid component codegen
on this loaded machine. Native GPU, Xvfb and browser checks passed.

Particles and ribbons. CLI
`7dee36699457b7369ef7d4a89a7ced46307977a1ba665fec7398e684f64bc823`
matched six Rust frames at 1× and 4× MSAA with effects in the startup
packet. Rust missed the first effects on a cold pipeline. Chromium
vs Vulkan mean RGB difference 0.03984, peak 54 at the trail edge.
Checked skipped frames, rejected inputs, overlays, transparency and
animation. Wchair mean 0.25869 against the same Rust capture.

Dynamic diffuse probes. CLI
`a6bc2932ff0fedce88ee144b3d431cca902d44738112ff906439bf98da043dd8`
vs base Rust `264de9214a0a60582c6ce4aeb20de450a69433a4eeb37668962d3129a4b26bc5`.
Frozen Wchair mean RGB error 0.102 → 0.066. In live runs the Wchair
mean was 0.08604, Gdev opening exact and gameplay 0.00968. A raw probe
texel differed by seven levels during startup. Material samples matched.
Chromium and Vulkan agreed within one level on frame two. Splitting
the GTEX scratch arrays restored Gdev loading. The two 1024² recipes
matched Rust over all 8,388,606 decoded bytes. Next compare traced
shadows and reflections on Showcase and Citadel.

Ray lighting tiers 1 and 2. CLI
`56625718df23ac4cc20cec0a02fbe52be43cb2538163e22c3ff3d1b82677ef41`.
Fixed packet, 26 frames. Mean absolute RGB errors fell from 1.134 to
0.250 on Showcase and 1.715 to 0.292 on Citadel. Six native 1× and 4×
captures matched Rust exactly after matching the observed warmup draw
count. Browser shadows averaged 0.0043 levels of error vs Vulkan. The
session suite passed with extra time for the external plugin codegen.
Both guest modes matched Rust's 130 packet pairs and both snapshots.
Replay and rewind restored lighting exactly in the test fixture.

Tier 3. CLI
`a285be7b52b5ffa67cf3ffae33e3e8a608a40fa5d034cce49f5b3243f360b0db`.
Same comparison with ray tier 3 forced. ReSTIR reduced mean RGB errors
from 0.974 to 0.350 on Showcase and 1.549 to 0.423 on Citadel. After
matching Rust warmup draws, probe-lit captures matched at 1× and 4×.
Cache-lit ones differed by up to 5 levels. Chromium vs native Vulkan
peaked at 3 with mean 0.0416. See pen-goose/QUALIFICATION.md for builds.

Subsurface diffusion. CLI
`aac633f7326adde40bb72445c937882e88f77b19970743d0b87abe5f6c224108`.
All six 320×240 material-switch captures matched Rust exactly (peak
error previously 12). Chromium at 960×640 was within one RGB level.
Decal, transmission, display, metering and protocol checks passed.

Lightmap CLI
`39337bf0a87e53182fd39bf692ce39f1fe8fdd3f0cc0c6686b67fc3e09b2a531`.
All four Vulkan jobs matched the Rust reference on chart UVs, utilization,
EXR bytes and decoded PNGs. The 805×664 job covers a second readback strip
and row padding. The renderer and baker share the instance tree builder.

Worker validation CLI
`4117621ac99df5b097afab2a154e62457cd5aab377422c2a5a6d1686abc28c9d`.
The packaged worker fixture (temporary @copy and 266-lane header update,
guest `e81add817ebd88de0dc0daab1a725390122588080acb068263041ab5a043afff`)
passed timeout and recovery. Three frames matched across --aot and VM
(fnv1a 641a755796aa8ff0). Both modes matched Rust on 130 Gdev/Wchair
packet pairs and both snapshots. Kernel batches still run sequentially.

Font CLI
`2220a13af0d859487243ab5dcbdeb71a3ee69abb9384f95b446cbfb49cd05feb`.
All ten TrueType atlases (eight Gdev/Wchair fonts and two Fredoka weights)
matched Rust on decoded RGBA and all 361 glyph records. CFF/CFF2 and
independent HVAR/MVAR remain open.

Gameplay checks CLI
`ed25ae9d8044cb20691aa3f99a35346f434b9ec27b2e9eb5aaf51b656b1430ad`.
Seeds 41–43 over 120 frames in both guest modes matched Rust step counts on
Wchair (18/22/18) and Gdev (21/22/32). Both guest modes matched the
reference fixture's reduced drag at frame 5. The interpreted Wchair
validation frame alone executed 152 million instructions.

Linux relay CLI and socket device identities are in pen-goose/QUALIFICATION.md.
Native TCP and Chromium peers communicated through both the Goose and
Rust servers on loopback. A separate Goose check held partial frames
for 520 peers, then checked every reply and the sorted lobby.

Linux spectator streams (current candidate hashes in pen-goose/QUALIFICATION.md)
matched the original Rust broadcaster's input for 330 frames, and Rust
watched a matching 950-frame suffix from Goose. A packaged AOT spectator
followed a live rewind with final hash b8fa95ccc5606730. The socket device
currently uses numeric IPs or localhost and a 32 MiB stream message limit.

Linux netplay (current hashes in pen-goose/QUALIFICATION.md) matched the
Rust host and peer over UDP and relay, 150 frames each, five checks per
run. Per-peer restore markers reflect local predictions. Three peers
matched after 650 frames. VM and AOT packages matched after 1,100 without
recording, and in a 75-frame Xvfb desktop session. A spectator received
440 final frames from a 450-frame session. The network transport supports
numeric IPs or localhost and checkpoints up to 32 MiB.

Linux push v1 (hashes in pen-goose/QUALIFICATION.md) passed both ways
with the Rust CLI, including interrupted transfers and checksum failures.
A 19-file AOT package retained its bytes and executable flags. An unchanged
push sent zero files. The Goose server rejects launch requests.

Linux dev tools (hashes in pen-goose/QUALIFICATION.md) passed Rust to Goose
and Goose to Rust control checks. AOT Gdev 04ccbc1d returned identical
section lists through both clients. After a seek and branch the surviving
269 frames replayed to 6068adbd2d62029c. A packaged AOT Xvfb run accepted
both clients. The network regression matched after 1,100 frames. Live
controls currently require a local session without scripts or streaming.

Packet inspection matched Rust pen-runtime after retained scene updates on
120 Gdev and 10 Wchair packets, including 260 comparisons. Repeating Gdev
six times exercised capture buffer rotation. See pen-goose/QUALIFICATION.md.

Static web export (b4d5d93) streamed a 32,218,112-byte game.tar. Node
and Python verified all 64 Gdev ZIP files and decoded the Brotli and
gzip copies. Chromium played the 789,149-byte compact Brotli player
offline and checked WebGPU undo in the full player. The 32 KiB match
window yields different sizes from quality-11 Brotli.

GPU extensions 65006–65008 matched 24 Vulkan captures from PR base Rust
at 1× and 4× MSAA, including animated selection and layered shapes.
Chromium differed from native by at most one RGB level for lines and
outlines. Four antialiased shape corner pixels differed by more than ten
levels (peak 64, mean 0.00125 across the frame). Current candidate hashes
are in pen-goose/QUALIFICATION.md.

GPU extension 65009 tilemaps and sprites matched six PR base Rust
captures, including camera rotation, atlas animation and Y sorting.
Chromium differed by at most one RGB level.
Six more captures with 2D radiance cascades matched exactly at 1× and
4× MSAA. Chromium lighting differed by at most one RGB level.
GPU extension 65005 mesh particles matched six native Rust captures.
Skipped readbacks preserved motion. Chromium matched native exactly.
Authored LOD selection matched all six native Rust captures at three
camera scales. Chromium differed by at most one RGB level.
GPU extension 65010 baked cluster selection matched all six native
Rust captures. Chromium matched within one level. Two-phase depth
culling remains open.
Flat meshlet baking matched Rust descriptors and reordered indices on
15 meshes (257,751 triangles), including six Gdev and Wchair samples.
Baked hierarchies matched the PR base Rust packer byte for byte for
all eight eligible cases, with six matching native grid captures.
Automatic LODs matched Rust errors and index streams on the same 15
meshes and all six native RGB captures at three camera scales. CLI
sessions passed with the candidate in pen-goose/QUALIFICATION.md.

Developer overlay tested with pinned goosew and wtime-aot binaries in
pen-goose/QUALIFICATION.md. Gdev game 708c08760e503ae4a4f9de20cb53921c3bd72e72730e4cb45dcef0891055b49f
and tools 1e30de7e63f015e9052c9339f2e36227f4e38fdae6281f49d86be34d41c59ebc
matched Rust clean, console and timeline RGB and the nine-frame recording.
Help transcripts include host-specific build timings. VM and AOT restored
after incompatible tool edits. F8 inspection and more service calls remain.

PEN_A11Y_AUDIT and the developer audit service now use the game's
clean picture. A three-frame fixture matched Rust report bytes on
Linux VM and AOT, including Xvfb GPU playback. Gdev and Wchair
eight-frame reports and input recordings also matched. Use the
current executable hashes in pen-goose/QUALIFICATION.md.

The Goose CLI and player support --trace FILE. Against the Rust PR
base, seven live recordings and 264 tick witnesses across those runs
and four replays matched byte for byte. This covers Gdev and Wchair
through position 38, restoring from 30 and branching at 33. A displayed
restore validates and restores again. A rewind with an unseen prefix
restores once in a fresh guest.

Linux --record uses FFmpeg for encoding. The synthetic two-color
synth fixture matched all ten Rust silent frames and raw stereo
samples at 60 and 29.97 fps on CPU and Vulkan. The mux keeps the
full video even when FFmpeg -shortest trims the Rust output. Packaged
headless and Xvfb AOT captures passed, including mute and buffer size.

Goose --history retains checkpoints by simulation time. Rust and Goose
matched traces, report states and recordings at 2 and 3.5 fps. A game
with separate --assets and --scene paths matched all four reference
ticks and saved scene bytes in VM and AOT. See pen-goose/QUALIFICATION.md
for the tested binaries.
Goose Vulkan --frame-budget matched all eight Rust final images and
264 trace lines under two budgets at four scene scales. Hardware and
forced queue timing both resized on picture 30. A direct AOT driver
reproduced the five Rust pressure and recovery factors. The remote
gpu and frame operations reported the adapter, half scale and timings.
Per-pass counters and shadow culling still need qualification.

Goose developer presets and selective bake matched the Rust host's two
JSON files byte for byte with VM and AOT guests. Checked escaped names,
range clamps, failed loads and ordered tune events after seeking.

Goose developer shot and record matched the Rust paused image and the
324-byte seven-tick recording. The 260-byte clip after a rewind matched
too. VM and AOT passed the capture checks on software and Vulkan.
The live console export and paused import matched the Rust save and
392-byte four-frame recording. Replay passed with the export removed.
Repeated --mod directories matched the Rust base recording and trace on
eight ticks across six modes at the corrected 1920x1280 headless default.
Both Xvfb modes and a two-run bench passed.

Goose GPU transform batches reduced Wchair frame six from 86 main draws
to 35 at 640x480. Gdev matched Rust at 7 draws and 76,178 instances.
Both kept identical before/after PNGs. The remote frame report matched
the three-object fixture including camera and shadow culls.

Large GPU batches and keeping merged solids in every view brought
Wchair to the Rust 38 draws, 21 instanced, 49 CPU-counted instances,
67,143 triangles and 468 of 2,864 culling bytes uploaded on frame six.
All three PNGs stayed identical. Chromium matched Vulkan on 35 instances.
Mesh filter feedback and ordering reduced Wchair's resumed frame-six
error from 1.345 to 0.186/255. Six Rust filter captures and the Chromium
4x capture matched. Settled startup matched Rust traces and recordings for
six frames each in rust-guest, Gdev and Wchair. The two Wchair recordings
replayed identically across hosts but differently from their live runs.
Goose batches deferred asset events on tick two with --no-settle.
See pen-goose/QUALIFICATION.md for hashes. The remote and checkout consoles now share
asset enumeration, swaps, material inspection and atomic writes.
Nine paused and stepped Vulkan pictures, including invalid edits and
recovery, matched Rust in both the VM and AOT. The developer
atlas captures every 30 ticks and renders isolated previews. Verified
16-slot rollover, unchanged screenshots and recordings in software and
Vulkan. Gdev's 248-frame overlay run matched Rust's recording, with a
0.159/255 mean RGB difference inside the preview and differences in
poll timing. Guest SHA-256 f93a6ed569c432260cfa697e86e0470a180c10d04e8545e28f74b41a86881e61
and console 868925184479bf016f41288cd05524333a1ddae27dd2c4e984d9af7c40b9a1fd.
Desktop audio meters matched captured PCM within 0.000002 per channel.
Mute, solo, reset and device availability passed with SDL dummy audio.
Hardware latency is unknown. The interpreter and AOT worker reported
2 MiB in Gdev and matched Rust's exported counters on the growing-memory
fixture. The interpreter now samples stacks during guest execution.
Verified start, pause, stop, clear and named caller order. Interpreted checkouts can
collect live system timings from main_trace. PEN_TRACE_SYSTEMS and
PEN_TRACE_LIMIT matched Rust on eight events, five dropped events and four
summary rows excluding timings. Verified 66 systems across two pages and
aborted nested spans. Unrecorded headless runs without a history consumer
skip the opening snapshot. Rebuild --session before testing --sessions.
Verified the rebuilt Wasm64 and AOT sessions against the Rust example,
Gdev (120 frames) and Wchair (10 frames), with main.scene when present.
Verified semantic capture over the shared console on the VM and AOT.
Twelve JSON replies matched Rust except retained_bytes. Goose stores a
shared schema and compact JSON. The 4,800-frame run retained 3,600
observations and evicted 1,200. Packaged report service
recordings matched Rust on all six requests. Crash and performance reports are queued locally.
The default CLI uses -O1. Both Linux players use -O2 with Goose wtime.
The desktop --headless --gpu replay matched the 90-frame windowed PNG.
For Wchair compare the CLI on the shipped assets. Loose vs packed assets
differ on 1,504 pixels at frame six (640x480). Gdev requires the same
initial save in both runs. Matched Rust’s trapped and test crash exits and queue kinds.
Reference shipping player 17515306374d868ba70b78c8281b04b761e918e2d1d9d03ec509e6dbdae9ab3d
built without default features. Matching Rust CLI cb01e4dc605a7b06a690b0a04d7f5e4d35102e2c081d90a8a90eacc436958cd7.
The exported launcher matched Rust's report delivery requests through
a local stand-in for curl. Set PEN_REPORTS=off to suppress delivery.
Eleven material cases matched the Rust CLI on recordings and RGB,
including missing fields, bad lighting, sprites, particles and ribbons.
Native --runtime selection matched ten frames on -O0 and -O2. See below
for the AArch64 cross-package results.
Binaryen 133 preserved the six-frame input recordings and packet hashes
of Gdev and Wchair. The Rust guest matched on screenshots and recordings
over ten frames with optimization enabled and disabled. Verified the pinned
build with 117 headless and 78 browser, GPU and desktop checks.
Packaged Gdev and Wchair matched six frames and screenshots at 320×240.
Verified Linux Steam scripts and itch.io channels with isolated local clients.
No store upload or Steam login. Both hosts passed the WGSL/CSV generator
test with squidc-goose 7d90a68cf44fb2fe7d79fbf6bbe24d28480dbfa5bf2bbbb09a432c1f4fa9000b
and Squid plugin 3e7dc1f0bcb861f667f0d0d33802bf9c9df5a3461c28acbc5725e72643ca2720.
The 64-call generator fixture fell from 190 to 20 ms median (six measured
processes, one warm-up, 31,655-byte module). The x64 player and shipping AOT guest
now default to x86-64-v2. Default, v2, v3, v4 and native matched over ten
frames (Rust guest). Virtual SDL2 and Chromium gamepads
verified input and rumble on two controllers. Both devices passed synthetic two-finger pan,
pinch and lift tests. Xvfb and headless Chromium verified right-button
lock, raw deltas and release. Wheel units passed in packaged replay and a
browser guest. Headless Chromium verified field bounds, Unicode
composition and clearing on focus change. Xvfb recorded Azé, and synthetic
SDL poll events covered composition. Goose and Rust matched codegen for a
Standard32 component (c20d6508fd345148fbcad2063f14610940d7c863f0ba1a25d3441636a6e11767)
and the same component with its shim first. Reordered Squid matched
eight files. Rust and Goose passed seven WASI calls in the same wit-bindgen
fixture (c9609c184bbd0fee310b04bc294464c5770e194db07c093f0c738beddbc19ab4),
including byte-identical logs. Timed poll and the one-second plugin
deadline passed independently. The matching 7d90a68c compiler and
3e7dc1f0 plugin built the Squid starter and passed its three tests.
The 15-frame replay matched with the same compiler gzipped. All pixels
matched frame 15 in the development GPU player, AOT package and Rust
replay at 320×240. The older
a4c2cb5 plugin emits panic instead of @panic, so its generated bindings
fail in lanes.sq with this compiler. No sibling files changed.

Desktop overlap checkpoint. The Wchair 4bf3d562 fixture matched all 90
inputs and trace rows across nine interleaved Xvfb runs at 1200×800 with
--gpu --aot --mute. Compared with 32360f9, median session time fell from
7.66 s to 7.30 s with device-local pixels and 6.38 s with --overlap.
Three samples per mode, variable load. An odd-width X11 image matched
offscreen readback. See pen-goose/QUALIFICATION.md for binary identities.

WebGPU canvas checkpoint. Use the Chromium flags in tests/canvas.mjs.
Without Vulkan SwiftShader, the headless compositor lost the device
even with a minimal canvas copy. The Rust example at 960×640 matched
36bf9f0 browser RGB on frame two. The native Vulkan comparison differed
by 581 channels, peak 15 of 255, on both browser versions. The filter
path still maps pixels and the achromatopsia fixture matched exactly.

Web profiles. Rebuild all three tiers with bash pen-goose/build.sh --web.
The 2D WebGPU build omits the 3D pipelines and retains world sprites,
tilemaps and shape layers. --web-compact --gpu selected the full renderer
on Gdev and Wchair. The mesh-free plugin fixture selected 2D.
Forced 2D refused Wchair and preserved the old site. Individual Cargo
feature pruning is outside these three precompiled profiles.

Goose packaging. With --no-optimize on the Gdev 04ccbc1d fixture,
84f0c14 took 111 s. Indexed face updates took 85 s cold, 8.5 s warm.
All 657 asset files matched and both new archives were identical.
Bump meshlets/packed-v1 if the packed output rules change.

Native loose meshes. Choose transform batches before meshlet culling.
The flat and hierarchy caches share PMSH validation. The 105-frame Gdev
capture matched 84f0c14 byte for byte in RGB. Both differed from the same
Rust cb01e4dc image by 0.00942/255 mean, 34 peak. Rust captures varied.
Wchair's opening mean was 0.08587, peak 17. The native GPU tests and all
browser profiles passed. Two-phase depth culling remains open.

Live device services. Desktop URL requests use SDL_OpenURL. Both device
binaries passed a Unicode address to a local xdg-open stand-in. The browser
guest checked URL and asynchronous clipboard responses under mocked page
permissions. No live external navigation or real clipboard was exercised.

Native kernels. Pinned wtime-aot lacks hardware_threads. Live desktop
sessions start up to eight AOT processes on first dispatch. Xvfb verified
one, two and three CPUs, including a packaged game at three CPUs. Use
PEN_KERNEL_WORKERS=auto to opt in headlessly, 1..16 for an explicit pool
or 0 for local execution. Three slots passed ordered context replies, 500 ms
timeout recovery, rewind, unexpected exit and packaged playback checks.
Gdev 04ccbc1d live and replay traces matched over 45 frames at 320x240
(fnv1a 7636b185eaf8defd). This trace alone does not establish worker use.

Compiled guest cache. Development --aot runs verify a private copy keyed
by staged Wasm, native CPU features, backend and compiler. --no-wasm-cache
bypasses it. Over 45 frames at 320x240 the median of three interleaved
runs went from 1.947 to 1.127 s for Gdev 04ccbc1d and 1.297 to 0.618 s for
Wchair 4bf3d562. Traces and recordings were identical. The Rust example
was slower with caching, so guests under 128 KiB compile directly.

Browser kernels. Each Web Worker loads the existing compiled player with
its own memory. Chromium's exported three-slot guest matched native RGB.
In all three profiles, a direct worker probe returned 42, 51, 64 in order
three times, accepted a replacement module, timed out at 509–516 ms on
a 500 ms budget, then doubled 9 to 18. The offline export check passed.

codegen --rust FILE exports or verifies the CLI's bundled host contract.
Run just sync-protocol after schema edits and rebuild. With plugin 3e7dc1f0
both CLIs produced the same eight Squid files. A clean pinned pen-codegen
run matched all 322,204 Rust bytes (SHA-256 9d8976accf128cbaa0d633b8221f580a69ae309d311ded95c8eadefb3d6c1f84).

Interpreter. Against bacae71, two interleaved pairs on Linux x86-64
reduced mean process CPU time from 6.53 to 3.12 s for Gdev 04ccbc1d,
19.26 to 8.38 s for Wchair 4bf3d562 and 3.86 to 2.27 s for Squid
codegen --check (plugin 3e7dc1f0). Four frames at 160x128, including
startup, gave identical traces and recordings for both games and the
Rust example. These are interpreter measurements under contention.
The guest AOT path is separate. All three browser profiles timed out
a spinning worker in 508–511 ms and ran the next job successfully.

Linux desktop Steam. Pinned steamworks-sys 0.13.0's Linux64 SDK exports
all 34 symbols used for stats, achievements, presence and Steam Input.
A local ABI fixture ran 18 service requests plus three input declarations
under Xvfb. Both packaged serial and --overlap runs read the two mock
controllers, emitted action changes and released them on disconnect.
Neither a real Steam account nor the overlay was exercised. The SDK is
supplied by the game developer. No client or SDK is needed for replay.

Steam Workshop. The pinned SDK headers and Linux64 symbols match the
18 Workshop functions. A Wasm session and local ABI fixture covered ten
requests, including a 20-digit id, two-step creation, an existing update,
subscribe, failed unsubscribe, installation and missing downloads. A
nonfinite scene preserved the prior scene. Private staging directories
were removed after callbacks. Replay left player data alone.

Component forwarding. Six projects generated identical files in Rust
cb01e4dc and Goose with Standard32 or Squid, wrapped zero, one or two
times. One plain Squid run hit a three-second override under load.
The default deadline passed all six. Using compiler 1c72719dc51744479d19cb1f8baf850b4abe6c27b6ebf9e0d01f18220135538c
and wrapped plugin 263c028c12b19b281607f711404ec20e68c4c6521e170e3de218801c3e43292d
gave starter module 9c6ebab281c0c2d40f59767d524949f88d2f6b80143c659b5e5334f13fe33df8.
All three guest tests and 15 replay frames matched the prior starter.

Linux ARM64. Build with just pen-goose --aarch64 on x86-64. An
-O1 CLI and player use a Goose directory device and sibling rename.
QEMU 11.1.4 CLI 63b13e3adf32858680b54f6ad011f282e37978ed2b5053df618dae65537a58ff
matched x86-64 on two frames each of Gdev and Wchair (160x128,
traces, recordings and PNG). After tightening device compatibility
checks, just test-pen-goose-aarch64 covers the Rust example CLI and
package on the binaries in pen-goose/QUALIFICATION.md. No ARM hardware
or cross-built desktop, GPU, network or native guest devices tested.

Display text. The Rust display function in crates/pen-runtime/src/locale
and Goose chose the same first direction and visible characters on 76,500
generated strings and the 91,707 Unicode 16 BidiCharacterTest inputs
(SHA-256 d04a51a90052dcd71c4e91ee5b3a9d973ee35c12406b5a99875ac8163c8f2804).
These runs use Pen's automatic paragraph direction even for rows with an
explicit direction. They compare Pen output, leaving Unicode's forced
directions and internal levels unverified. Regenerate display data with
Python 3.14 and pen-goose/tools/unicode_tables.py.

Linux SDL upload. Local GPU frames now pass mapped rows with their
original pitch to SDL. The buffer is unmapped before returning. On
Xvfb 90 repeated 1200x800 presentations took a median 716 ms vs
1220 ms. Two live pairs averaged 1608 ms vs 1748 ms on the Rust
example. Wchair timings ranged from 22 to 54 seconds under load.
Both games preserved all 90 trace entries and recordings in each run.
Direct X11 Vulkan surface variants were slower on Xvfb and discarded.

Browser pacing. Headless Chromium with SwiftShader started Wchair's
33 render pipelines one per repaint, down from a burst of 32. The
mesh test holds GPU completions and checks two pictures in flight,
then resumes. Startup is variable. Two mesh pairs took 4.0–4.8 s
before and 4.8–5.2 s after to first queue completion. One Wchair
pair took 81.5 s before and 76.5 s after. Treat these as timing
samples, not a speedup.

At b3995d1 plus upstream 4ff68fff, merge tree 3d8bc5c6 built the CLI,
player, browser and Squid plugin. The plugin built from that tree
(91da40454d602ae44f1065fc552c9495d2fb445ddbc8284ebb07409689a1089e)
still emits bare panic, rejected by the newer compiler
cad95801411491611c1a24fbe1c1ed60682c38b20b3e788f5bc6f982700c0133.
With the compatible local plugin
3e7dc1f0bcb861f667f0d0d33802bf9c9df5a3461c28acbc5725e72643ca2720,
Cube Game passed all three tests and 15 live and replayed frames
(e4bd3cb737136fcc). Language syntax stays in the plugin.

Compiled gameplay. Browser builds select platform/web/engine.goose and
use JSPI to suspend a guest at its exchange import. Goose retains byte
copies and checks the ABI. Development tracing keeps the interpreter.
Browser and Linux AOT hosts produce local kernel bytecode on first use.
Three pairs per game with a warm Linux cache, 45 frames at 320x240,
produced identical traces and recordings. Wchair median elapsed fell
from 408 to 99 ms and Gdev from 412 to 72 ms. The Rust example took
25 and 24 ms. CLI Wasm SHA-256 b593bb347d792a21c1891d088b603f37f96597a708ff0fd62fae31613e014537.
Against the 1ef2542 browser player, SwiftShader finished Wchair's
first picture in 42.6 s vs 72.6 s and the mesh in 3.84 s vs 3.81 s.
Wchair's longest repaint gap was still 29.1 s in this sample.

Browser development. The compiler plugin can supply devtools.wasm
alongside game.wasm. The two guests reload independently. The
Chromium test checks pause, step, back, replay, rejection and recovery
on software and WebGPU. The WebGPU overlay test requires zero ordinary
readbacks and one for the isolated 256×160 preview. Static pages
leave the keyboard shortcuts and developer guest disabled.

Developer frame timings. Headless Chromium with a held queue measured
381.7 ms pacing and 0.7 ms rendering. Delaying canvas acquisition by
120 ms reported 120 ms acquisition and 0.6 ms rendering. Checked the
sum through a tools guest and the native remote protocol. The same
browser test bakes overrides into a temporary checkout and checks the
busy reply and log. Current executable hashes are in pen-goose/QUALIFICATION.md.

Browser accessibility. The exported Arabic fixture publishes the
game tree, modal selection and caption. Blocked controls stay inert.
ArrowRight sent one increment action and the game changed the slider
from 50 to 60. The console test observed one action in the tools guest
and none in the game. The page restores focus after a tree change.

Native PEN_A11Y_DUMP. Compared the 235-frame Gdev menu script, Wchair
startup and three caption timings with the pinned Rust host. Every tree
matched. The reference clears the Squid trap word at byte 772 even for
pen:guest/1. Keep test packets outside that word for comparisons. Goose
leaves ordinary Wasm guests' memory at that address alone.

Linux AT-SPI. Build --desktop, set PEN_A11Y_ATSPI=1 and run the game
or desktop package. tests/test_atspi.py uses an isolated bus. The
pinned Gdev guest 04ccbc1d received Settings focus, activation, Fog
focus and a value of 1.5. The 628-frame recording f0e7b69ddcb6f4114c8e4fbdff0ea336a07e4a615495109c9ab3a2f058b1973f
replayed on both hosts with identical trees and trace SHA-256
02984ec2a54a9402eeee06852afd4f2d55ad351eb44b65ddc0d8d328db815305.
The shipping test exercises a separate control fixture and live events.

SDL visibility. A 115-frame guest toggling hide_cursor left the XFixes
image visible throughout before the fix. On both desktop renderers the
image now goes visible, hidden, visible with unchanged FNV 641a755796aa8ff0.

Guest traps. A custom-section fixture reported the same panic on the
Goose interpreter, compiled Linux guest and Chromium page. Invalid UTF-8,
bad lengths, unknown kinds and duplicate tables fail at decode time.
A stale site in initialized memory did not decorate a new failure.

GPU visibility. CLI c8dfaaebbb80480a43bc0936e64645e161da03920a463e65d01dad0796a034ba
matched all RGB pixels on 21 Vulkan captures against Rust cb01e4dc.
At 321×241, moving a wall over an instance batch previously gave mean
errors of 7.35 and 7.34 RGB levels at 1× and 4×. Both are now zero.
Disabling the second meshlet pass delayed the reveal by one frame in all
four flat and hierarchical cases. Chromium matched both native reveals.
These comparisons used forward depth. See tests/occlusion.py.

GPU depth convention. CLI c6b81ce98e826adadcd70bce0632872b8b75fd70c8ca383f57898dc90f4c9fd3
matched all 12 steady reversed-depth Vulkan captures against Rust
cb01e4dc. On a projection switch, Rust had zero draws during shader
variant loading. Goose kept the object visible. The next frame and the
capture after 30 more ticks matched at both sample counts. The Chromium
switch matched native Goose exactly. 63 device and 45 browser checks
passed. Bounce matched Rust on three images. Both failed the same six
Citadel and Showcase goldens. Fresh host-to-host mean absolute RGB errors
on those six ranged from 0.33 to 1.25 levels, with peak difference 167.

Wchair 4bf3d562. Rust, Goose VM and AOT agreed on the six-frame input
recordings and on each live and replay trace. With clean data, live
matched replay. A quicksave with SHA-256
d0bfe5dd26e61264820f444ebee861764da40fd474de0b9837f485e24815273e
gave recording 37130fb514d7c795c9ac712a3343cd2e8599d3db484947fce72ef20d1789556d.
Live and replay first differed in view translation lanes 33 and 34.
The game rebuilds the follow camera on restore. Keep guest-specific
camera state out of the host.

Component lifts. CLI ac94c8011d51b11ad03942f9e00c68d0aca2cdbb4e21322f08a81e7d9eeefddb
ran the validated Squid component with renamed core exports and allocator
67be6cb1df8bff29bd0309f8f74a0393e24a6aa83448eca10e48fb5331832302.
Rust generated eight files. Goose checked them, compiled Bounce to
70b5c04cad53ea27faa609e2583769e304ee844cd080fdfb2b88cdef6e0ed613
and passed all seven guest tests. The independent direct-instance
fixture exercises a decoy, post-return and a mismatched memory owner.
Canonical calls still require one synchronous UTF-8 wasm32 reactor.

Component imports. CLI 8f3b4296eaae7291cce4768055c53accf0c7ea52085429686fd1aced8c070c46
followed direct and table-based imports in Squid component
b652f24396b51238c58823da763f009d5d5ff4483d86a009c8d1dc960e2822b4.
Private names for files, guest execution, logging and monotonic clocks
preserved the generated sources, Bounce hash and seven tests above.
The independent fixture also binds a private clock called now to resolution.

Resource bindings. CLI ceda8d23eee79d880c4bedece892d5828f9d04d558a095bddc0cfb46cb7a323d
matched Bounce and its seven tests after renaming session, child and WASI
imports and the destructor in dc61c9d56efe3c2758e46523b1fa4f4e24b42f3caa030f4205c0aa3d6560896f.
With PEN_TEST_COMPONENT 3e7dc1f0bcb861f667f0d0d33802bf9c9df5a3461c28acbc5725e72643ca2720
and PEN_TEST_SQUID_DIR compiler 674950e13b9b2276725747aa6ed4e9ce1fccbcd65b352b6ef3f0e17056d9db66
the native run passed 135 checks including the fresh starter's three tests
and a teardown trap before publication. Use a matching plugin and compiler.

Browser audio. Full player e43a1a4002233a2400eea43bf5817402cdb474aba6731341d48766f23bc5fe30
and sound.js 9fc15620b120dd56312b1fc478592e27a39e9fe75ee5dfbbf95a5f8cbff32a5d
passed all 45 browser checks. Chromium scheduled an overlapping 22,050 Hz
one-second WAV on every picture. For 4, 16 and 65 ms repaint delays,
scheduled gaps in roughly 1.5 s dropped from 959, 1048 and 1317 ms to
zero. These measure source schedules, not speaker output. The mixer uses
a second instance on the page thread, so a long task can still underrun.
The two Linux targets passed the native suite and desktop PCM references.

Frame profiling. CLI 30456de3ee7c718ba5ca083acfa2e169920ffb2be54093b3a67fe7f897d4522b
and player e1868ebfdbf2d9418d12b5ec226a1bbc945669c040a9cf47412cdbd4aaed531b
support PEN_FRAME_TIMES and PEN_PROFILE_FRAMES. With PEN_PROFILE_WARMUP=2,
PEN_PROFILE_FRAMES=3 and PEN_TRACE_OUT, Gdev at 320×240 produced 33 events
and the same recording as Rust, SHA-256
833d0e1c53a4cfd18a7184a19dad3c22c18b67239f3a6be8a0942d912f4c3025.
The native device times encoder finish and submission directly.

Graphics presets and web host selection. CLI d551f083ef90d166ac68da0f2ebee4316ed4ec7ed4e36ec5e4de3a655ce2d36e
and player eb2fd2f0db3839fb545074358127760d0ba7bffe7ed99eb775baac1949a3e825
passed 136 native checks. With Gdev presets b2aca21b68202999a68743a235c5ab4da9c18ac6357ee682e1e05de01e15f4c5
three frames at 320×240 matched Rust recordings for low, handheld and
auto (high on the RTX 4080 SUPER). Web host overrides select a complete
Goose browser directory or its installed single player.

Shadow bundles. CLI 736202e5d5d96d124fa0f38bb230808129596b6f71ff7cc25247f276a98f763d
and device 67919f968f7ae4b35082a659d47510f3916b68f0a13cd31b41fd664a245a599b
reused 684 Wchair and 60 Citadel depth draws on frame 45. Compared with
d1467eb, input recordings and final pixels matched at 320×240. In two
interleaved pairs Wchair medians after eight warmup frames went from
33.0–34.0 to 24.0–29.2 ms and Citadel from 2.46–2.52 to 2.28–2.44 ms.
One earlier ten-frame Wchair comparison differed by one RGB level on one
pixel, also seen between unmodified runs. Camera passes stay uncached.

Startup diagnostics. CLI 83ede503dbb91f89d242995e4a25fce6f9cad9d394ea84fd9569d255f52048e5
and player 59ffb6fe342c9366d677a6240d4c6ffc27e522b85d24d4db3603d334b5549a1a
support PEN_STARTUP and compile-time PEN_BUILD. The Rust guest example
produced all seven settled phases. Immediate startup still differs in
asset delivery timing from the asynchronous Rust renderer.

Desktop pacing. CLI 343bd984f313fa8dc89e4bc9a6e0a8027ac718ffa7fda6e47664adf365a5b36a
and player ef0eb5ecd94a27bfba3001cbc02f3fdf8e20b6bc7e6482ff8d03f5fe0cb9b064
were tested in Xvfb with SDL disk audio and under a private AT-SPI bus.
Update the player and window device together. The poll and presentation
headers carry audio counts. SDL2 provides only two display sync modes.

Browser time. Full player 9e6f2ed5cb4deb6cd62771c58ba83bcd46126f0b9697238976b3f19b1cc2cfd9
carries elapsed time through the guest exchange. Headless Chromium checked
uneven frame intervals and a held replay clock. Pixel comparisons control
the test page's clock at the same 60 Hz used by the headless reference.

Browser replay. Full player 04f53bb3d3617c8319181530f174b14ba42663b0d9a42d3da4f48bb03dfd4955
opened both file and fragment links to a 21-frame Rust recording, paused
at its final picture and resumed live. Native playback of a five-frame
browser recording passed. QUALIFICATION.md identifies the paired hosts.

Browser file transfers. Full player b46a2dad0cc11a7696a13ed2ddc03b08327561f4329fb9181b06179a2b121807
matched the final 320×240 native frame for all three transports with
SwiftShader on both ends. Native NVIDIA versus SwiftShader differed by
up to 11 RGB levels in 271 channels. The browser retained its previous
save after a refused load. Native play loaded a browser console export.

Browser persistence. Full player b2902d4cdf9ab1f6bcfda43fdb2e88c6d72d9bb0fb65aa9985c6f8e57b01d1b2
with web/storage.js opened the Rust IndexedDB layout, advanced a seeded
counter and resumed a 6 MiB autosave. The previous player failed to
persist that quicksave. The game and tools keep independent snapshots.

Plugin strings. CLI b8166dda2bb2dc3e5fe5198c8db6b8302eadaa36eb1b3e5f17b69ecb5ed82297
accepted UTF-16 and compact adapters with direct shim table arguments.
Wasmtime 49 verified all three strings from each codegen fixture. The
wit-component 0.258.3 logging examples have SHA-256
bc9b7566fb826fcb6e1f4d597a61ccf01204159b8dc82739f0a6aaee4616f118 and
7ca51a225dae507e3f19b6edfe7948e804dd904669f48ab1bf5ecd20442c5b72.

Static web tools. CLI 7d1d821a2669a70c40e7aeb5c650606078d6eeecdf51b50692abca9cb85a3e14
and web player 156c281793911a0a537b2f66e2fec23cdd3a4e6b79a8410ab42b20871ec867ad
exported Gdev with its developer console. The 1024² GTEX recipes now
fit the browser's data regions. Chromium replayed the 480×320 native
recording d688f36a8a9c23fe11bcff1c63c631ea81e656247d61d2e92d0f78da38b10113
on game.tar 11e8416388a9252d135c312c34a9dc64cba3658eadaecd2f6646a8a1a016a484
to frame nine, packet ae95f0fafac2a0dc. Native play loaded the console's
3,876-byte save. The original pen-web input test replayed all 38 events
on the Rust example. On Gdev's slow software renderer the test found none
in the five-second replay window.

Plugin allocation. CLI a22cf424ec0daf6d6ed72236b88ea332504bba932e72f42efaa08fe409b6a4d9
passed 138 native checks. Wasmtime 49 and Goose accepted separate import
and export allocators on both wit-component examples with SHA-256
1d05661e1a9b5e1a94843e0ae257f4a92c9134a46d7cd8462f4e4d0b76661c16 and
e5b0cf8b9e7a624a13940469a534729342ef5a2f33a0ab1278224efa8c20c0ed.

Desktop Steam. With CLI 22080b496d1f575b8b0de15801be08b668f537af17af2d6378841f01c085827b,
138 native, 66 device and one AArch64 check passed. Xvfb exercised
both desktop package launchers and all ten diagnostic commands with
a local flat API fixture. No real Steam client or cloud storage was used.

GPU diagnostics. Device 8a1d0fbe4fe0fe642eaee881d7bc1b58a811087f71cac991b483fcf50b6d0b96
and callbacks 2e46b9117c23c26d7d6c87c8b02b20b77f0b4293f217669b68a7a1136d5661df
passed shader rejection and recovery with and without PEN_GPU_BACKTRACE.
The stack includes the failing WebGPU call in the device process.

Software rasterization. CLI 3d1768116f6253d7f09009e6a851387ffd8ab31f10653c835c193b8e3ed1c3d4
replayed Gdev recording 657c4cf317eb965c2be0f7459e10161b69d2498b8638d6366d655432ee64d31c
at 960×640. Median render time on frames 2–9 fell from 230 to 105 ms
against 12e7b75. All nine live PNGs matched. The original pen-web input
test now passes on Gdev with browser player
820f69f38d2bc9420cb831bd5a0e6a99254ca80af37bb7b3f4b5c5e3c9665681.
It saw 38 live events and the last 14 again on replay. Unhandled keys
now reach the game even when its modal has browser focus.

Wasm arithmetic. CLI 77cde444953ebe35f1d7b6942c22266de294dbe8dbef416ffd4bc19361a1bdf6
passed 140 native checks. Both it and the AArch64 CLI under QEMU matched
V8 for four rows per SIMD instruction (256 instructions). On x86-64, a
local WABT harness used test-guest to run 24,327 SIMD, 13,588 scalar
and 1,271 control-flow return and trap assertions from core tests at
cc535ada1aa21cfaa3cabf3ac73b89acef78a0a0. These are execution samples.
They exclude module validation, linking and exhaustion checks.

Browser mixer. Headless Chromium passed 53 checks with sound.js
4935d7ff29e3aa4875a4d63f76268a42dc06c3992e92021565c02bbe910cc70e and
speaker.js 9067a1719d26c29ab296196abf762b386cb410640e0902e29ee1eff4ffccb476.
During 250 and 600 ms page stalls, silent output on an already playing
WAV fell from 248 and 581 ms to zero. This measures the Web Audio output
graph. Loading assets and decoding Opus still require the page.

Plugin instances. CLI 30ea81c30b0dff4eca9ef6eed3c8a5419bc315c0c219380083370d3bb48858ba
passed 141 native checks and the cross-build passed under QEMU. With
split Squid component e8ffcc09350a84cd9d3e09bca0906a8f86df9003e9d46e702294d9342aa55576
and compiler 6b173286e9a32dafed35dea62fcbad03624db5d4341bee1c5ce884ebacaec1c5,
Rust and Goose passed all three starter tests. The old CLI selected the
discovery instance's deliberately trapping compiler destructor.

Plugin diagnostics. CLI 2ac2bef385b82c45652fd1cbf87d49adc5393499ad5eefa7fa6f7a4e94ac15e4
matched the formatted Rust blocks for unknown value, unexpected character,
syntax, delimiter and type errors in the split Squid starter above.
The independent identity plugin also checked generated source, test
overlays, related locations, UTF-8 columns and optional WIT fields.

Live compilation. CLI 7d3523b417c8c368d6ca89335128926fb3b1e826ca4bfecd506f817d8ae4a8b8
kept both output files and live instances unchanged on source touches.
The VM and AOT each accepted two game replacements and one console edit
and replayed the recording. Chromium also passed live WebGPU reload.

Render diagnostics. CLI 549152d32dfaa26aedd1a1aaf8dcbf8b5bcd652d3c5dc1fec082b484f4dd43bc
passed 143 native checks plus the AArch64 run under QEMU. All 21 exported
pen-protocol cases and three pen recovery guest errors matched Rust.
A separate Goose harness over 38,220 mutations and truncations matched
all 38,187 Rust decoder errors. Twelve more packets failed Goose render
validation after successful Rust decoding. Compare with pen-render using
valid header defaults before drawing conclusions about renderer parity.

Renderer checks. With Rust decode_frame plus pen_render::validate_frame
as reference, the 38,220 cases above, 1,862 single-lane header changes and
33 cases with valid renderer defaults matched on acceptance and errors.
Header acceptance differences fell from 191 to zero. The test corpus used
Goose harness c5c1eaf8ea13790c9af3965bde82f84d6425216ad167bc372935c94d646c86d8
and Rust oracle b89fa5b7c7dfb2c1d59acd8f172075ec8855bbfd81baf4450d0a025f396f50ab.
The controls passed 67 desktop/device checks and 53 Chromium checks.
After ordering the fog error before a degenerate solid, CLI
e5f4718aeb77a55133cefc929f0cb41d047adfff8edf82ceed5437209ffa0b9c passed
the original 24 cases, retained scene hashes and the settings tests.

Rejected frames. CLI 95812a0c588eee45ac2a2d3cc83c0fc8ecff23b76769bdd7728328cd38bdc7d1
passed 146 native checks. Both guest modes preserved the live counter
through a rejection and a bad replacement. Matching Rust, production
stopped on the truncated, oversized, nonfinite and startup fixtures.
Headless Chromium passed WebGL and WebGPU recovery, including meter
reports delayed by two polls.

Development history. CLI 380470a0e6feb3df33578ca7787c4435270fc16b5d23eb0e1b47f0d195861a56
passed 147 native checks. An explicit Pause during a rejected frame
kept the host at one accepted frame instead of 43. WebGL and WebGPU
stepped backward and forward across a reload. A remote session changed
the counter increment and verified that seeking from an older checkpoint
invalidates the subsequent checkpoints. See pen-goose/QUALIFICATION.md for device and web identities.

Guest timeouts. CLI aa1717ca5028357629d2b16704a97933dd4f2613cfc33db800ca5aed60f7873b
passed 150 native checks plus the QEMU package test. A stalled development
tick now pauses after five seconds. The interpreter and AOT worker recovered
the last accepted state and stepped after a six-second manual pause.
The same stall in production returned status 1 at 60.01 s and 60.02 s,
respectively. Browser JSPI remains synchronous inside each guest call.

Browser restore. CLI e6d6aa1fb5e81122fec60af6ad851343ce9e83bef31f70f49646d3c7c7858aa3
passed 150 native checks and the QEMU package test. Chromium now shows
the malformed field after a quicksave load fails, including with Rust's
restore.wasm fixture. The prior session advanced two more frames.
All 38,220 packet mutations and 1,862 header cases still matched Rust.

Browser without JSPI. CLI bbb2c688de8513e0f54195fc99ffad08c951a5a15a9fd510c09bfa88aac383dd
and web player d1e74c3af110ba37ca63ab08f506f066868834134e6249d5e8a62cbb53f06b3f.
Headless Chromium with JSPI removed ran the same Goose player in an
isolated worker. Static replay via link, fragment and file matched native
WebGL and SwiftShader WebGPU pixels (packet 4686bfac4882a529). Worker
kernels, both audio outputs and the 6 MiB IndexedDB case passed. On Gdev
archive 463e6b6c9752f3ead78412432f533d24e7c3aa51321fa4011e7be3f562c08f07,
software medians for frames 4–24 were 216/212 ms with the interpreter
and 171/170 ms with JSPI. See pen-goose/QUALIFICATION.md for device hashes.

Clean Squid starter. With CLI bbb2c688 above, Squid source
97810de916f50d4fdfdf70d52e66f23d07908edd built using goosew v2026.4-8
gave compiler cdbe51846c1ae88e103b67e422608ca560652a6505886e318e451ec33243f8b1.
Both the freshly built PR base plugin
ed03cec436b0429ed6861aa196354f1059a98bc9d4dce2d21f0aacdfd18f236a
and upstream 4ff68fff plugin
91da40454d602ae44f1065fc552c9495d2fb445ddbc8284ebb07409689a1089e
passed generation, check, 3/3 tests and 15 frames plus replay. The guest
was c580d2229cf8df4c27341a047c4a1277a2ba6d22ae34e445d805f5861bd833e3.
Recording and PNG matched the newer local compiler/plugin pairing exactly.
The older compiler still accepts the generated panic and $Some syntax.
See the clean setup in pen-goose/README.md.

Compiled browser guests without JSPI. Same Gdev archive and player above,
interleaved on Chromium with JSPI removed. Median frame intervals for
frames 4–24 fell from 201.47/201.05 ms to 176.21/176.01 ms. JSPI measured
156.67 ms. First frame fell from 6.15/6.25 s to 5.57/5.56 s. Trap location,
restore rejection, 6 MiB saves, replay, mixer, kernels and WebGPU passed
with both execution paths. The original browser input scenario with the
worker path replayed 38/38 Gdev events and kept the canvas focused when
the console replaced a modal. Worker identities are in pen-goose/QUALIFICATION.md.

Linux ARM64 cross-packages. See pen-goose/README.md and QUALIFICATION.md.
Zig 0.17.0, Debian 12 sysroot, QEMU user emulation. GNU packages now
include optional SDL, network, guest AOT and Vulkan devices. A single
recording matched x86-64 traces in window and offscreen mode under
lavapipe. Opus, AT-SPI on a private bus and loopback passed. No physical
ARM test. With PEN_KERNELS=0, three software frames and replay (160x128)
matched the x86-64 interpreter on traces, recordings and final PNG for
Gdev 04ccbc1d139310f06c55572772cefa319b99f06e669c9a4106b7a41e2b8daef3
and Wchair 4bf3d562e4d427c87bb0cb05822bd2ad381ef1de22be1772df8ccd4ddc20d3ae.
ARM guest.so SHA-256 in the same order
96bfae964c4bee532dbacb79dfc9013d095ed8e7f1685f6a3962ab40bba4897c
8898be82b8e5df4b7c449857d20065c3b4416da17b3726a6b4b86d10a47d4ee1.
Native x86-64 passed 150 CPU and 68 device checks.

Plugin WASI. Two private wasm32-wasip2 builds of the stock plugin with
a probe generator matched Rust Pen on generated files and log bytes.
Filesystem probe 60b9877735917e6ece86ce072fcb2c861962fed4d83397db43dee8fc1630bbca
and stream probe 0c02452e60886bcbce5fda48ba0abceef9b21599f48dc58844b91a66c287ee90.
No preopened directories. The checked-in WAT covers the same calls and
two failures. The documented stock compiler pairing passed all 14 plugin
checks including separate discovery and compiler reactors.

Asset loading. Gdev browser game.tar
463e6b6c9752f3ead78412432f533d24e7c3aa51321fa4011e7be3f562c08f07,
960x640 Chromium, software path with JSPI. From 23fb206 to this candidate,
longest task 4,523/4,767 to 270/275 ms, first frame 5,506/5,732 to
3,745/3,457 ms. Replay at 320x240 matched native packet f14e51ad4e80876f
and prior browser screenshot pixels. New native decoder matched all
1,000 zlib streams. The six Gdev instance recipes (89,217 records) took
225/231 ms vs 801/804 ms, output SHA-256 unchanged
1d686be944390c930e9538ed9874440449a73fb0a918c95308900fc3aa48757c.

Compiler processes. From 4e6fc7b, the sample plugin went from one to
five passing probes covering normal echo, '=' in a program name,
missing grants, writes after close and a zero read limit. The checked-in
fixture also tests stderr and argument separation. The stock plugin
pairing passed 14 checks. Include both pen and pen-bin from
pen-goose/QUALIFICATION.md when comparing process behavior.

Plain guest ABI. Ten variants of examples/rust-guest, including a
conflicting wtime:allocate export, repeated exchange imports and
alternate arena names. Rust Pen, Goose VM and Goose AOT accepted
the same seven variants. Inputs, outputs and snapshot matched for
all three frames of each. Four mod variants also agreed. The WASM
source stays unchanged when binding the private wtime allocator.

Plugin wrappers. At c6133a8 one of ten layouts generated the Rust
outputs. All ten now match, including nested private imports and
exports, an unused core module and Standard32 fixup initialization.
Nested Standard32 6902c69a778f8e4a1d2cc7fd5044645e0d17d54e6db3eb408338f62499729505,
nested Squid 94104bc060a5d0e72b759758f35ffc4f8470f50bf180500229a072afd577765f.
Across those layouts and seven JSON settings cases the checkout
comparison matched all 76 generated files, including 1,041 numbers.

Browser replay. At d86185b WebKit 26.6 stalled before the first
guest call. Its player now uses shared memory under isolation.
WebKit 26.6 and Firefox 160 on Linux software graphics matched
native replay pixels and packet 4686bfac4882a529 at frame 21 with
and without JSPI. Run tests/test_browser.py --replay-only in
pen-goose with PEN_WEB_BROWSER and PEN_WEB_EXECUTABLE set.

Variable TrueType. At fc09b17, 37 of 315 advances differed from
Rust. Mapped and implicit HVAR, MVAR and 16.16 interpolation now
match all 315 advances and uncompressed RGBA pixels. A wider run
matched another 42 atlases of 72 glyphs at 21 weights, Adwaita Sans
regular 8381c33b9a44f066f2b99dba3d416a2342891e28c956a35dfd8d16ee2987e6d4
and italic a3dc55af75f746756596dca37f3ff7c0f0b015f2fd2e87f2cf0ef4a69d4f3015.

CFF and CFF2. At db3364c all 45 installed-font cases failed at
the TrueType outline check. The new reader matched Rust metadata
and RGBA in those cases and a wider 7,721-glyph run. Seven Noto
CJK collections matched on 441 more glyphs. Synthetic font hashes
for tests/fonts.py are 50c605c3f751638e90ee0e14bcbdb32ee899c355cdb77033dc5f5e11520071d1
and 6449e6edb98a05fc34cb9fb8b989e40abba1dd53d800bb56042f512de47e89de.

Native viewport inspection. The CLI and player in
[QUALIFICATION.md](pen-goose/QUALIFICATION.md) support F8 and scripted
`/viewport` controls in GPU checkouts. On Vulkan, the three-draw guest
0c7569a1eec3a8d0b8b1aa82a3bd1d306bd1fe22f2f7ebfad4321187a01fd0b9
matched Rust cb01e4dc605a7b06a690b0a04d7f5e4d35102e2c081d90a8a90eacc436958cd7
on five scripted captures, the 15-frame recording and the two final
captures after an Xvfb click and hover. Live SDL and winit startup
pointer events differ. A zero scene scale now renders at 1×1 with
full-size UI. The five camera modes and invalid inputs in Rust's
picker test matched in the isolated Goose AOT harness
3a2098a49ad9bacffa02dc1188610d2ef2d9c0474697a14fafc67ef1d9c2edc3.

Native system tracing. CLI
c4eda7032194bc2b371f197ed694ee5ffbdbd298c7a577659f5d381224db77fc
and the ARM64 build under QEMU matched Rust cb01e4dc on trace events
and summaries excluding time, including mismatched markers and a direct
trap. Both x64 execution modes retained all 14 frames across a restore
and paged 66 live rows. SHA-256 for the normal, paged, mismatched and
trapping guests respectively
```
336991aa62fcc44602d1120ff3ea32335fb40de26c7b34ecec2c2442f05c6daf
6a36f9721a83ec2dc81b7ae78733ccfc442169588b11f5fb8c17d1a2f63a34cf
bf3bdd2539fd08d49848a28f611e0081e13c5e066528cbb958a60f6b1bd4a394
25a3464497571ddf07e516b20ec614ee2edaa2ffc9f36ac085209a193686e501
```

Component method aliases. CLI
fe482b42fab270bc0739fa461981fef0b215d3c1e995ef38457be45212ecd3bb
matched Rust cb01e4dc on 143 generated files across 26 validated
layouts. With the documented Squid pair, wrappers
bf1c78da52fb5a98cbfc20ec11ee428db405b5f4baf395e75150baa39f5ea5d9
and 5f5cb0db65040d4b21201230aa19d1c954c959549cf629fb6433fd95703c7ed4
each passed 3/3 tests and built the same game
c580d2229cf8df4c27341a047c4a1277a2ba6d22ae34e445d805f5861bd833e3.

Windowed checkout runs. CLI
7a5fde0763c84c8dd4dfcc4a83bdf95385775fe3c352459f5b05a711446ab9d7
matched Rust cb01e4dc in Xvfb on clean and selected frames for
0c7569a1eec3a8d0b8b1aa82a3bd1d306bd1fe22f2f7ebfad4321187a01fd0b9.
The Linux ARM64 player
3217b90dc66081e5a2e3a185600ef770662bc0e7b7413a58e1e3af0580480353
matched c22fbec4 under QEMU on 15 Gdev and Wchair frames each,
including recordings, traces and final software captures at 160×128.

Shared visual suite presentation. CLI
fb6b4f76f20b1d07b17f850ca96abadf9acb189380d0c879e015e0f5e80948ed
and browser player
6a1523fe9177ded20dd67ea1fcf0b903abe7085f6f5ae1115df83d0146e4d6b0
load the compiled module and catalog once per visual suite and share
renderer state across isolated scenario guests. Against three fresh
Rust runs on Citadel and Showcase, average RGB error across the six
failing checked-in goldens improved from 0.659 to 0.342 levels out
of 255 (repeated Rust runs varied by 0.281 levels; repeated Goose
runs were pixel-identical). Full native, GPU, desktop, AArch64 QEMU
(231 passing checks), Chromium JSPI/no-JSPI replay, and codegen
freshness checks passed.

Direct WebGPU swapchain presentation on Linux GPU windows. CLI
7567ba18720e5cda168afaec8bab139772940ffb6be0e1ba29f37be43ced7728,
`pen-window-gpu`
26888fe81744a15f7b11331cbbb140bcfbb7d3242a70e3d24b283e85fc0d4cb3 and
AArch64 `pen-window-gpu`
44627ede64da4098cff2bbdea4235922612689f7b906255827d4f47b615000aa attach a
native `WGPUSurface` to the SDL2 X11 or Wayland window and blit rendered
targets straight to the swapchain with zero CPU readback across live
play, windowed replay, dev sessions, and scripted frames between
captures, honoring all six `PEN_PRESENT_MODE` values and falling back to
SDL2 readback when WSI presentation is unavailable (`PEN_GPU_SURFACE=0`
or lavapipe under QEMU). Verified in Xvfb on `259×171` (`readbacks=0`
for 45-frame live and replay runs, `readbacks=1` with one mid-run shot,
exact X11 pixel equality) plus full `test_desktop.py` (GPU and SDL),
`test_gpu.py`, `test_pen_goose.py --sessions`, `test_aarch64.py --gpu
--aot`, Chromium JSPI/no-JSPI replay, `codegen --check`, and `cargo fmt`.

Browser audio worker offloads. `browser/sound.js`
be8b08b885717095128286fd49ca618d5f9c239c9deed639bfbd42a244680e35 mirrors
`dev/build`, `catalog.json` and catalog sound assets into a worker-local
`MemoryFS` (synced on dev asset revisions), demuxes and decodes
mono/stereo Ogg Opus inside `pen-mixer` via WebCodecs `AudioDecoder`
(falling back to page `decodeAudioData` when unavailable), and runs the
Goose mixer in `pen-mixer` even for the scheduled-buffer fallback.
Verified across full `test_browser.py` (including JSPI and no-JSPI WAV,
mix, and streaming Opus with 0 page-thread file/Opus hops and continuous
Opus streaming across a 300 ms page stall) plus an explicit non-WebCodecs
fallback run (`segmentHops=4, fileHops=0`, matching all 4,800 desktop
samples).

Browser `?spectate=` live WebSocket viewing. CLI
360301147761378d690d7c9bc1db1fc4f887c756e9d96c54af9cf8e6aaa8a0bf,
browser player
788147bbf07307f7a019ac7c68ee28a003ce6f193dfb96c2c09ec921826774e7 and
`browser/index.html`
57c91dd8e37bb2a692246a71102451aae6b799a3a7ab4a02102a746840bb1363 add
`?spectate=ws://...` support sharing `watch_apply` (`PSTR` v1 Start,
Frames, End) with native `--spectate`, auto-resizing the browser canvas,
handling host rewinds, preserving browser saves, and pausing cleanly on
stream end. Verified across all 8 suites (`test_desktop.py --gpu`,
`test_desktop.py`, `test_gpu.py`, `test_pen_goose.py --sessions`,
`test_aarch64.py --gpu --aot`, full `test_browser.py` including JSPI and
no-JSPI `?spectate=` rewind + live native `pen desktop --broadcast`,
`codegen --check`, and `cargo fmt`).

WebGPU capture after direct presentation. The Chromium development
test in test_browser.py --gpu reproduced the empty readback on 6e83e74.
The full player
1633c8a82210663b5dda0b9a740323e336dc4a4fa9ee26da78c1887f05f86d6a
passed preview, save and screenshot exports, dismissal and further edits.
The browser suite without --gpu does not cover this transition.

Goose wtime integration for pen-goose. The native compiler comes from
mewhhaha/wtime rewrite/goose 288d45d346efbe9319d7d0cead7453b3452d1d8c.
Use bash pen-goose/build.sh. Only the bootstrap consumes v0.10.0.
The local patch adds path resolution, unbuffered flush and a 64 GiB
x64 virtual reservation ceiling matching ARM64. The CLI needs separate
regions for the larger CLI and player when packaging. Both targets use
the stock directory and atomic write imports. Retire the patch as
upstream adopts those changes. See pen-goose/QUALIFICATION.md for hashes.

A clean fetch and a local archive with goosew v2026.6-2 produced the
same compiler. Two self-hosted rebuilds matched byte for byte and the
self-hosted compiler reproduced the CLI ELF. The 71 Linux device checks
passed. QEMU passed cross-packaging, replay, Vulkan, guest AOT, Opus,
loopback and AT-SPI. The x64 AOT guest comparison used PEN_KERNELS=0
at 160x128 for three frames. Input recordings and packet traces matched
Rust cb01e4dc on Wchair 4bf3d562 and Gdev 04ccbc1d.

Both CI jobs on 7b3cf9c trapped at --version. The x64 CLI charged
64 GiB at startup. Guard pages alone still charged more than 25 GiB
during Wchair startup. Use MAP_NORESERVE for standalone memory64,
matching the sparse private host. /proc showed nr instead of ac for
the 64 GiB mapping. The previous CLI passed all 163 local host and
session checks on the larger machine.

Nested component imports. Six validated Squid wrappers for files,
random seed and environment passed Rust codegen checks. Goose went
from zero to six after resolving each host method through its original
interface. Both hosts passed three starter tests and produced c580d222
with the nested file wrapper a91ec791. General component linking is open.

Initial self-hosted wtime pin for PR #5 was rewrite/goose
8a51818a35b7161bd454916e64ea9d8a6e985da8. The earlier v0.10.0 bootstrap
is gone. On a clean build goosew v2026.6-2 emits a temporary compiler
through cc from that pin. It compiles the Goose wtime-aot Wasm. Local
archive, clean fetch and self-rebuild produced b8e24036. See
pen-goose/QUALIFICATION.md for full digests. Both x64 and AArch64
CLIs and players and the x64 session worker matched the previous
bootstrap byte for byte before the web edit changed source stamps.

The CLI imports the same revision to link private core instances.
Four validated Squid wrappers went from zero to four matches with
Rust. QEMU ran the two-module aliased case. The nested files starter
still produces c580d222 and passes three guest tests. The native
suites passed 165 host/session and 75 device checks. On 14 frames at
1280x720 with PEN_KERNELS=0 both game traces and recordings matched
Rust cb01e4dc. That build issued over 16k draws per Wchair frame.

Browser mixer. Do not reapply startup silence after underruns. Allow
two extra queued blocks after a gap in game updates on AudioWorklet.
With two CPUs, a 94 ms worker stall and 300 ms page stall, the Opus
test went from 58 to 88 active quanta out of 94 in Chromium without
JSPI. The scheduled fallback retains the original queue duration.

Private function aliases now work between helpers. Four additional
validated components with two or three helpers went from zero to four
Rust matches. The nested files starter still produces c580d222 and
passes 3/3 tests in both hosts. General sharing of reactor memory and
component resources remains open.

Linux meshlets. On the RTX 4080 SUPER, Wchair 4bf3d562 frame 14 went
from 16,276 draw commands to 220 for the same 818,775 triangles. With
1280x720, AOT, PEN_KERNELS=0 and no per-frame GPU timing readback, the
two pairs measured 20.46 to 10.49 and 36.64 to 12.58 ms (median frames
11 to 45). Rust cb01e4dc took 3.26 ms. All input recordings and packet
traces matched. Load varied. Frame 18 differed by one RGB level at one
pixel even with PEN_GPU_MULTI_DRAW=0. Inspect per-item preparation next.

CLI 0c8f1d96 reproduced the Rust packet traces and recordings on
45 Wchair frames (0ea5e86e, 44b3f4c0) and 14 Gdev frames (d8695230,
f18d557a). Passed GPU, desktop GPU, browser depth and meshlet checks,
ARM64 QEMU devices and the three-helper plugin on QEMU.

Plugin linking on PR #5. x64 efcea81c and ARM64 eba6f5c6 use the
same pinned Goose wtime store for components that share core objects.
Seventeen validated wrappers matched Rust cb01e4dc on generated files
after the initial eight memory/table/global cases all failed. Both
hosts reject lowered clock calls in realloc and post-return. The
QEMU CLI ran a projected clock component and a WASI list allocator
that grows memory. General composition of component resources is open.
Keep conventional reactors on the Pen interpreter. The Squid codegen
experiment took 1.53 s there and 31.72 s with every instance in wtime.
Both produced protocol.sq d2cd5f4d. No forced path was shipped.

The 45 Wchair and 14 Gdev traces and recordings above matched again.
QEMU desktop, GPU, AOT and both Chromium replay modes passed. Full
candidate digests are in pen-goose/QUALIFICATION.md.
The native and session suite reported 159 passes with the repository
Squid component, file grants, test discovery and destructor checks.

GPU draw order. x64 4e954e07 and ARM64 2d55bc92 sort indices and
validate the previous order each frame. At 1280x720, 45 Wchair frames
in old/new/new/old order took 10.60/10.46/10.44/11.28 ms (medians
for frames 11–45). Item preparation took 2.85/2.54/2.66/3.05 ms.
The captures differed by at most one RGB level, including on reruns
of the same binary. Rust traces and recordings still matched on both
games. The GPU, desktop and focused browser checks reported 59 passes,
including 64 translucent draws reversing order. QEMU passed all four
ARM64 checks. No change to the wtime pin.

Goose Ultra against 11402b7. x64 7e72869e and ARM64 f2ff8265 use the
same tier and storage limits as Rust for ray grids and temporal weights.
Chromium switched from tier two to Ultra, allocated the full reservoir
and matched native Goose within 6 levels (mean absolute error 0.040).
Six grid cases, the native/session suite, all 58 GPU/desktop/QEMU checks,
both packet freshness checks and formatting passed. Rust 945f18bc and
Goose agreed on all 45 Wchair and 14 Gdev traces and recordings. Plugin
30683251 passed the starter with Squid 97810de9 (compiler cdbe5184).
Squid 0.15 rejected the upstream generator's panic call in lanes.sq.

Browser shader warmup. The full web player 71b34640 accepts
window.penOptions for on-demand material and inset pipeline preloads.
A held compile left at least three other pictures free to draw in
Chromium with and without JSPI. Both paths matched native pixels.
All 74 browser checks passed, including live tier switching.

Goose component codegen. x64 10c3975b and ARM64 e7c3d2d0 use the
pinned wtime component runtime for import-free generator graphs.
The sibling clock fixture returned 41 then 42 and agreed with Rust
11402b7 on schema, extensions and settings. The plugin suite passed
19 checks with the matched Squid pair. QEMU passed this fixture and
both shared-storage fixtures. Wchair and Gdev traces and recordings
still matched. Host-importing graphs retain the existing Pen linker.

Mesh uniforms and bounds. x64 f327cf04, ARM64 08c4cdd6 and browser
1c73d261 reuse static draws and clear stale shader inputs. Wchair
1280x720 medians for frames 11–45 fell from 11.38 to 8.55 ms and
10.65 to 8.98 ms. A separate run against 11402b7 measured 9.02 ms
vs 2.92 ms for Rust. Traces and recordings matched for 45 Wchair
and 14 Gdev frames. The desktop overlap fixture now replies with
both the feature mask and storage budget.

Host services in composed code generators. CLI 7d1411c0 on x64
and 84b7f86e on ARM64 link WASI clocks, randomness, Pen log and
run-u32-packet through Goose wtime. All 20 plugin checks passed
on x64. Rust 11402b7 and Goose agreed on all five wrapped guest
fixtures. Direct QEMU runs passed with 30 seconds per invocation
(the fixture's one second expired under emulation). Arbitrary
resource composition and sibling compiler services remain open.

The same pin now reserves 64 GiB of virtual space for wtime-aot
itself (2f45e1c2, self-rebuild identical). The larger CLI exhausted
the previous 32 GiB reservation at -O2. Both optimization levels now
build. Wchair -O1/-O2 medians were 8.86/9.20 and 9.38/8.12 ms
with identical traces and recordings. Keep the smaller -O1 default.

### Browser features and video textures

The exporter recognizes all 39 feature names in pen-web. Native
and browser WebGPU now use Pen’s YUV shader for bundled Y4M. The
wtime Goose pin for this test was 8a51818. With bounded file reads, its x64
compiler ELF starts 50001060 (cold, local and self-rebuild match).
See pen-goose/QUALIFICATION.md for complete hashes. Native x64 and
QEMU ARM64 passed the video fixture, Chromium matched x64 with and
without JSPI, and Rust 11402b7 matched the traces and recordings for
45 Wchair and 14 Gdev frames. Over frames 11 onward, Wchair medians
were 9.08 ms Goose and 2.93 ms Rust. Two ray tree experiments were
discarded because whole-frame gains were inconsistent.

### Generator file imports

Codegen and compiler sessions share the checkout’s read roots.
All 17 file cases that failed before the change now pass on x64,
including five components compared with Rust 11402b7. Six sibling
generators passed under QEMU ARM64. The x64 plugin suite passed
21 checks with the documented Squid pair. See pen-goose/QUALIFICATION.md
for the tested compiler, CLI and player digests.

### Generator process imports

Bare generators, sibling components and a wrapped Squid plugin passed
the helper round trip using the compiler's named grants and child
transport. Rust 11402b7 passed the wrapped case. The x64 suite passed
163 checks and QEMU ARM64 passed both generator fixtures and all four
package checks. WABT 1.0.34 rejected stdout in the fixture builder.
Using a named file fixed both affected tests locally with that version
and all 22 plugin checks passed. Digests are in pen-goose/QUALIFICATION.md.

### Composed WASI services

Two Rust-built generators with an environment provider now match
Rust Pen 11402b7 on generated bytes and log output. The same files
and logs matched under QEMU ARM64. The x64 suite passed 23 plugin
checks with WABT 1.0.34 and the documented Squid pair. The wrapped
Squid generator also matched Rust output (35 seconds for Goose to
check).

### Composed compiler sessions and test discovery

The shared component graph now supports all three Pen plugin interfaces.
Tested the Squid compiler wrapped with a WASI environment provider
(3bbf684c33e6a6d08f1fc893427a77907a795b8978767644eff1bf79e87f1db6)
and squidc-goose 6b173286e9a32dafed35dea62fcbad03624db5d4341bee1c5ce884ebacaec1c5
on copies of Gdev 1199a92, Wchair ebcd51a, Ink d8d436e and Squid 6b73811c.
Rust Pen 11402b7 and Goose produced identical SHA-256 values.

| Project | game.wasm | devtools.wasm |
|---|---|---|
| Gdev | 1d5d0d483a70b4b08a3b9d3cef7d37069028a9e4cedcfd535a3d4734c8735e17 | 776a2b66fc35a1a120a7738bb11cf507f020f10fb2716d8322d7ff7ce9972fb6 |
| Wchair | f1aa954148b57588284c09683889bb2d5232679104181451d3ffc8dfdfabe3bf | 737b9e7c29943e53a1192338b22d03324ea10603ab5cf49ece95450946917f59 |

Both 45-frame packet traces and recordings matched at 1280×720 with
PEN_KERNELS=0. Median frames 11–45 on the RTX 4080 SUPER with concurrent
QEMU CPU load took 2.33 vs 1.76 ms for Gdev and 10.91 vs 3.86 ms for
Wchair (Goose vs Rust). All 165 session checks passed before deduplicating
graph startup. The smaller CLI passed 24 plugin checks and the ARM64 QEMU
run including compiled guest and GPU replay.

### GTEX v3 filtering

The 656-file Gdev asset check fell from 14.35/14.35 to 12.84/12.76 s
in paired x64 runs (Rust 1.32/1.43 s). The Rust packed texture reader
and Goose produced identical bytes for both salt textures at every mip
and for seven sizes from 1×1 to 4×16 and 16×2. Software, WebGPU,
Chromium with and without JSPI and ARM64 QEMU checks passed. Candidate
hashes are in pen-goose/QUALIFICATION.md.

### Linux launchers

The x64 CLI d5341ec8 and shipping player 40bf5faf passed 165 host
checks and the device builds passed 31 checks including QEMU. Mesa
lavapipe matched headless screenshots across the CLI and package.
Both games matched Rust traces and recordings over 45 frames and with
184 frames of keyboard and mouse input at 1280×720. The scripted run
used `wait=20 key=Enter wait=30 down=ArrowRight wait=60 up=ArrowRight move=640,360 wait=70`.
Final RGB mean/peak errors in levels were 0.023/36 on Gdev and
0.103/22 on Wchair.

### Native GPU final capture

With PEN_FRAME_TIMES=1, PEN_KERNELS=0 and --screenshot, the 184-frame
script above now needs two readbacks including startup, down from 185.
On the RTX 4080 SUPER, median frame times over frames 11–184 fell from
5.71/5.61 to 1.88/1.69 ms on Gdev and 23.81/23.93 to 13.69/14.27 ms
on Wchair. The final CLI 859fa1a3 with desktop capture enabled matched
the Rust traces and recordings again. Gdev's PNG matched the earlier
Goose run. Three Wchair channels differed by one level, also observed
between baseline runs. Paused and final shots matched in a separate
21-frame run. The GPU, desktop and ARM64 tests passed 65 checks.

### Temporal reprojection and texture filtering

CLI 83caee4e matched Rust 11402b7 on both 184-frame traces and recordings.
Rounding the view-projection product to f32 before inversion reduced
Gdev's differing RGB channels at frame 92 from 61,786 to 178 (peak 39)
and at frame 184 from 57,089 to four (peak one). Seven earlier samples
through frame 72 matched exactly. Wchair's final mean/peak were 0.101/22
versus 0.097/19 between two Rust runs. Median times for frames 11–184
were 1.25/1.14 ms (Goose/Rust) on Gdev and 13.45/6.09 ms on Wchair.
A 2×2 texture with an explicit level-one sample now matches Rust's red,
green, red output when switching filtering from zero to one and back.
All 66 GPU, desktop and ARM64 checks passed. Chromium matched all
three frames with and without JSPI, plus native temporal and reflection
captures. The isolated two-frame backdrop test still differed during
startup while history converged. Rust settled over 62 draws in the
eight-frame capture test. Goose uses a fixed warmup.

### Browser audio timing

An 80 ms delay before the third mixer packet reproduced the Chromium
CI mismatch at sample 3,328. The 60 Hz test clock now advances at the
send. An 80 ms delay after the first scheduled PCM block reproduced a
second mismatch at sample 1,806. Apply each clock snapshot when its
packet is consumed. On two CPU cores the scheduled output and worklet
matched all 4,800 desktop samples for WAV, synth buses and streaming
Opus, including the no-JSPI mix and stream paths. Tested sound.js
f6529d70, with the player binaries unchanged.

### Goose wtime compiler and plugin runtime

Pinned rewrite/goose 69b13286aabfd75f238fd1aa50f3355b822c6d1b.
With goosew v2026.6-2 the compiler rebuilt itself byte for byte
(04aa83f7). The x64 CLI fell from 56,072,992 to 45,080,288 bytes.
Both -O1 and -O2 built. With the default -O1 CLI 644e1fbc all 165
host and session checks passed. QEMU passed all four ARM64 checks.
With this wtime compiling both hosts’ guests, 184-frame traces and
recordings matched Rust 11402b7 for Gdev and Wchair. The final RGB
mean/peak differences were 0.000001/1 and 0.097/22. On a shared RTX
4080 SUPER with concurrent CPU work, median frame times were 2.27/2.37
and 23.28/8.89 ms (Goose/Rust), with 20.30/6.70 ms in Wchair rendering.
See pen-goose/QUALIFICATION.md for artifact identities.

### Native hardware ray queries

With goosew v2026.6-2 and Goose wtime 69b1328, build with
`bash pen-goose/build.sh --desktop --ray-query --guest-aot --http`.
The optional wgpu-native v29.0.1.1 extension exposes acceleration
structures to the Goose device. Stock WebGPU uses compute traversal.
The 52 GPU and seven desktop GPU checks passed on an RTX 4080 SUPER.
Both paths reproduced moving and removed shadows. Stock Mesa and
Chromium passed the focused lighting cases. ARM64 under QEMU passed
all four checks, including rejection of a mismatched GPU library.

On CLI d423d755, traces and recordings matched Rust 11402b7 over
184 frames with both traversal modes. Hardware Wchair built 59 mesh
structures and updated the instance hierarchy 184 times. Its final
RGB mean error was 0.101/255 versus 0.095 between Rust repeats.
Gdev differed by one level in four channels. Binding WebGPU functions
at startup saved 0.6–1.0 ms per Wchair frame in an isolated comparison.
On this shared machine total medians with hardware enabled were
1.31–1.44 ms for Gdev and 15.36–20.46 ms for Wchair vs Rust
0.99–1.12 and 4.49–4.70 ms. Wchair compute took 14.99–15.30 ms.
Hardware support is optional. No consistent speedup from traversal alone.

## Goose Windows and macOS players on PR #5

Build from Linux with `bash pen-goose/build.sh`, then use `--windows`,
`--macos-arm64` or `--macos-x64` plus `--desktop --gpu`. See the [package
commands](pen-goose/README.md#windows-and-macos) and [candidate
hashes](pen-goose/QUALIFICATION.md#windows-and-macos). All three
start from Wasm64 `9fcb3e8560f4eab6eda2b1cf3010e39e2946a18a45d162df99ecac848057a09e`.
The portable compiler ELF was
`c5132726906c0c46a62086acc2fcfe826b86f359623c7992bfe275f3e22b321e`
from wtime rewrite/goose `69b1328` with the process backend patch.

`test_portable.py prepare` passed on all three baseline builds. Under Wine
the Windows game matched Linux's example recording and software and
Vulkan screenshots. SDL played the reference voice and Opus fixture.
A 60-frame Windows example with the default optimization split took
76–80 ms vs 396–474 ms at baseline in a separate build experiment.
Native Windows and Apple execution is checked separately by CI.
Guest AOT and socket devices are still Linux-only in these packages.

## Goose HDR and Windows memory on PR #5

`bash pen-goose/build.sh --hdr --desktop --guest-aot --http` builds
the optional Linux display and ray-query APIs with wgpu-core 30.0.1.
Use `PEN_HDR=1` on an HDR window. All 53 GPU and seven desktop GPU
checks passed on the RTX 4080 SUPER. Synthetic display capabilities
covered extended sRGB, scRGB, HDR10 and padded PNG output. Real Gdev
and Wchair recordings and packet traces matched Rust over 184 frames
in both scRGB and HDR10. Physical HDR output remains unverified.

Both Mac architectures passed native CI on `46385c2`. Windows exhausted
its commit limit on the audio test. The portable backend now commits
only touched Wasm pages (36.1 MiB vs 27.4 GiB under Wine).
Portable compiler ELF `46513f1509e8ccfe084c4e98848c53cc6e469f189a7fc351915042f3e5ff92b2`,
player Wasm `b902180904a746135688bba6b9a8a3ba7b95dec24c4996a2f61eb65426b0d30f`.

## Streaming package updates on PR #5

CLI `fae72fdc33255e5e022f381da34cc3af54e9d7195f8c3613bdf8892a7a3d2960`
and player Wasm `ea2bc9105d6106393557a9168769620631b3733062dcbacc0be95c1538da4ff8`
passed 166 host/session, 53 GPU, 24 desktop, 76 browser and four ARM64
checks. Windows under Wine and all three cross-package update checks
passed. The 210.5 MB Windows package previously exhausted a data region.
A 3.6 KiB Goose patch and a 3.2 KiB Rust patch for edits to its 184 MiB
executable both reproduced the target manifest in Goose. Rust also
installed the Goose patch. No change to PENPATCH v1.

## Windows and macOS guest compilation on PR #5

CLI `80c41fbbdee6d09850fe69a823b769d95424bb59b40bc5cfc0b0be09a5449167`,
portable wtime `5b136dfd50ee45444cb9787f5db3c4940a8676f5beec54a0527606886ebb7821`
and player Wasm `975da1e6bc411031f7f368fc6ecdb3e63baa8a63be270c89a5178b9f249ddfa7`.
The `--guest-aot` builds and `--aot` packages passed all three target
checks plus the Linux, ARM64 and browser suites. Under Wine, Gdev and
Wchair matched Rust recordings and packet traces for all 184 frames.
See pen-goose/QUALIFICATION.md for the guest DLLs and pixel differences.
The interpreter passed on native Windows and both Macs at `381c657`.

## Native network play on PR #5

CLI `d566759fa7abb239689f4faba9844fee21d67892071795a502de0c4d1f15b992`,
player Wasm `90722c2589706c1524b4b3a95c4024a4aec0a9e2b5f05e978dc964047b1214c5`.
Use `--network` on the target build and `pen build`. Windows under
Wine and Linux agreed over UDP, a TCP relay and a live broadcast.
The 360-frame peer and viewer check passed, as did the three cross
packages, four ARM64 checks and 166 host/session checks.

## Native movie capture on PR #5

CLI `5bd805a8b5a91c9e0f29b82dd6c18fa87a10310d46d9789d495c65e93b469592`,
player Wasm `7909bf368bbfe2e503e3f3e3236f7f23ec49f3279c2cae0624d935225b2e9278`.
All three package checks and the Windows run under Wine passed with
FFmpeg, GPU readback, PCM, Opus, AOT restore, UDP peers and a viewer.
The optimized Windows player at `d69f81d` matched both 184-frame Rust
traces and recordings. See pen-goose/QUALIFICATION.md for startup.

## Native report delivery on PR #5

CLI `a0bc840b796af479414a25327516c6fc8d07dcbe2ec363be65f7e507c99a2492`,
player Wasm `c4412cf46ead1a0b1438ceea6f1e9984b7a45a9a0fd74abf486eb0f16e7ecb06`.
The packages use the same Goose queue worker, consent checks and
curl protocol. All 166 host/session checks, three package checks and
the combined Windows run under Wine passed. Delivery tests used only
loopback with synthetic reports.
All four AArch64 checks and 76 browser checks passed on the same sources.

## Goose wtime plugin signatures and native kernel pools on PR #5

Pinned rewrite/goose 4b1487f3d79502886589f92d6cb28fdad72bc3af.
The CLI now uses wtime's signature comparison for compiler and discovery
methods. Function parameter labels may change. A changed variant label
fails before publication. With CLI 4ec6b3f0b70064e50619fd0d7d5829e8daff80c8eada25df6024ca833a83ef0d,
all 166 host/session checks passed. Windows under Wine returned distinct
results with two and three kernel workers, then matched live play using
recorded answers. Both macOS packages built and the ARM64 Linux package
passed four checks under QEMU.

Reused the composed Squid plugin 3bbf684c and compiler 6b173286 from
the source pair above. After moving the checkouts, Goose and Rust
11402b7 built identical modules at the same paths. Gdev produced
19d031b584e8538b670a60dcaabe9b3fca4e53179333894bd7e2431d97190598 and
Wchair 77c6f465ebd277a4216e3670d758ba0ca29d48baa27afa39df115a07bf9b55bd.
Devtools hashes stayed 776a2b66 and 737b9e7c. The 184-frame traces and
recordings matched. Median frame times on this run at 1280×720 were
1.22/0.85 ms for Gdev and 9.16/3.19 ms for Wchair (Goose/Rust).

## Packaged Steamworks callbacks on PR #5

Windows create, subscribe and unsubscribe replies use 8-byte alignment.
The Linux and macOS records use 4. Under Wine creation and subscription
went from false failures to the expected replies, matching all ten Linux
requests. The fixture also covers restart before play, stats, controller
input and offline replay. These checks use a local library only. Linux
passed 17 SDL and seven GPU desktop checks, QEMU passed four ARM64 checks.
Window devices were 6f20133b27be8f35427e94f9e0fe36c288c621abed6881419088eeada8add3a7 on Linux
and 129fb4335d690f9d933f415d33eadfcd6dd9448eee8f3ef32c497b68ed10d805 on Windows.

## Main-camera draws and asynchronous GPU profiling on PR #5

CLI ecb22b7effbfc9c2db50d250560083d72ac869b64f8e10a3cb249fbdc7d3c89c
and offscreen device 76cc5cf738aa1ea3f223a3156fb6b2745de72e53e713d1af14d1dab2bba16a79
matched both 184-frame traces and recordings against Rust 11402b7. All
182 shared frames per game matched on draws, instanced draws, instances,
triangles and shadow faces. Profiles now keep pictures on the GPU. Use
only the `frame N` lines for host medians. On Wchair the profiled figure
is 5.71 ms vs 3.18 ms for Rust. See pen-goose/QUALIFICATION.md for
conditions and digests. Remaining profiler differences include retained
slots, local lights, ray buffers and DDGI.

## Linux asset paths on PR #5

A full-root CLI run now follows absolute checkout links and resolves
parent components after symlinks. All six layouts matched Rust 11402b7
on the same one-frame trace. The scoped launcher still refused all
three outside paths. CLI 9a4450fa36972de5bbf02acb750722b562fcb4104f0f1ab123066b6696f3a36c
passed 167 host/session checks and ARM64 passed all four QEMU checks.
Linked and direct wtime source caches built identical compilers and
remained identical to the archived source after bootstrapping.

## Intel macOS player builds on PR #5

The Rosetta job timed out launching a new copy of the 162 MiB quick
player on `0f3f2b2`. CI now uses the optimized Intel player. Splitting
large generated functions reduced the optimized cross-build from 569 s
to 216 s on Wasm 5ad8e5dc. The 64 MiB player 05ab2c1f passed the Linux
package checks. Keep the native Windows and Mac runs separate from
cross-build evidence.

## Local lights, ray buffers and pass timings on PR #5

CLI befc92b8 and device f573d531 kept exact traces and recordings over
184 frames of Gdev and Wchair against Rust 11402b7. The 182 shared
frames per game also agreed on culling, light grid and ray instance
bytes, uploads, transformed instances and resident slots. All 12 local
light captures matched Rust. GPU profiling now breaks out all 13
passes and their total. Wchair's median GPU time was 3.17 vs 3.14 ms.
Host time and DDGI probe scheduling during asset arrival still differ.
See pen-goose/QUALIFICATION.md for the workload, results and hashes.

## Worker synchronization on PR #5

In the no-JSPI player, a notification from a previous exchange could
wake the next wait and end play before the pause shortcut. Waking a
waiting player at the sixth frame reproduced the CI save failure.
The page device, guest and player now check the shared state on every
wake. Chromium kept the 6 MiB snapshot, paused and reloaded after the
forced wakeup.

## WASI compiler resources on PR #5

CLI 7bdba5b8 returned the same restricted network handle and WASI
errors as Rust 11402b7 in eight codegen runs. The test plugin ran both
directly and with its environment supplied by a sibling component.
Pen uses the Goose wtime socket types without invoking socket services.
The bare reactor fixture also checks stale and wrong-kind handles.

## Shared instance buffers on PR #5

CLI 2a098d31 and device f573d531 matched Rust 11402b7 on instance bytes,
writes, recordings and traces for 184 frames each on Wchair and Gdev.
Wchair uploads fell from a median 58,640 to 7,040 bytes. Gdev dropped
from 400 bytes to zero. The sparse test moves retained and immediate
instances and changes a tint, then repeats the packet without a write.
DDGI counts differed on 12 of 182 shared Wchair samples. Host frame
times still differ. See pen-goose/QUALIFICATION.md for the comparisons.

## Native asset decoding on PR #5

CLI 227ca266 and device 1b2927f9 reduced the first complete Gdev frame
from 6.66 to 1.30 seconds. Wchair took 4.75 seconds with repeated
Vulkan pipeline compilation. Both 184-frame scripts kept the same
PNG, with traces, recordings and upload counts matching Rust 11402b7.

## Vulkan pipeline cache on PR #5

CLI 1fd64d05 and GPU device c536e0f9 share the Vulkan pipeline file
with Rust Pen. With the driver's disk cache disabled, warm startup to
settled dropped from 5.76 to 1.36 seconds on Wchair and 2.88 to 1.29
on Gdev. Both 184-frame runs kept the previous PNG, matching Rust
recordings, traces and upload counts. See pen-goose/QUALIFICATION.md.

## Probe boundaries on PR #5

CLI e05a6cd4 adds translation after the linear part of each transformed
bound. The new boundary case matches Rust at 36 probes. For Wchair,
all 184 instrumented frames matched with identical warmup and resource
arrival. Normal loads still vary. See pen-goose/QUALIFICATION.md.

## Goose wtime SIMD on PR #5

CLI 11e7b10b uses rewrite/goose 7dd38f4322fe64b52f873637844812b2386b3d9a.
Keep platform/wtime-simd.patch until the branch preserves coalesced vector
locals across branches and the parallel path handles vector drop and select.
Both compilers reproduced themselves byte for byte. The composed Squid
plugin reproduced Gdev and Wchair's game and tools, including checks
against the same 184-frame Rust recordings. See pen-goose/QUALIFICATION.md.

## Goose asset checks on PR #5

CLI 110c6a6e and device e378b0c8 share CPU decoders for mesh, GTEX and
sound validation. Rebuild both with `bash pen-goose/build.sh --gpu`.
The launcher compares their source stamps. `check --assets-only` needs
no Vulkan adapter. Median lint time fell from 8680 to 1476 ms on Gdev
and 598 to 231 ms on Wchair. See pen-goose/QUALIFICATION.md.

With `--hdr` or `--ray-query`, offline WGSL validation now calls Naga
in the existing platform library. CLI fda499ca and helper b073d1bb
matched Rust Pen 11402b7 on 32 shaders and all 181 diagnostic lines.
The macOS ARM64 baseline also bounds object size before linking.

`serve --allow-run` uses the receiver's installed player for bundled or
loose Wasm. Sender-provided native files never run. CLI 007987d0 and
player f9c4de3f passed both senders, Xvfb, per-game replacement and
shutdown checks. Use `--http --desktop` for windowed playback.

## Streaming geometry on PR #5

CLI 2a136e46 and GPU device 2583208c kept Wchair's catalog meshes on
the GPU as new geometry arrived. The 724-frame Gdev and Wchair traces
and recordings matched Rust 11402b7. See pen-goose/QUALIFICATION.md
for timing and remaining pixel differences. The GPU, desktop, host,
ARM64, browser and packaged Windows checks passed.

## Material sampling and contact shadows on PR #5

CLI a89609fb and GPU 9fed165f matched both Rust traces and recordings.
Across 46 pictures per game, pixels differing by more than 24 levels
fell from 807 to zero in Gdev and 10,489 to 110 in Wchair. The latter
are on high-contrast edges. Joint palettes matched at frames 165 and
480. See pen-goose/QUALIFICATION.md for the two Rust runs.

## Late loads on PR #5

CLI ecc35ef2 and GPU 778940a0 kept the 724-frame records and traces.
Wchair's first complete frame with an empty geometry cache fell from
4.43 s to 2.58 s. Frame 271 took 25 ms on repeat runs and 150 ms with
`PEN_ASSET_PREFETCH=0`. Use `PEN_FRAME_TIMES=1` for prefetch counters.
The loose asset and driver comparisons are in pen-goose/QUALIFICATION.md.

## Headless overlap on PR #5

CLI 4c881a7e and GPU 466bc68e overlap one offscreen submission with
the next guest call using `--headless --gpu --overlap`. Both games
matched Rust over 724 frames. Wchair's median went from 7.31–7.65 ms
to 5.40–5.70 ms. Rust measured 3.28 ms. See pen-goose/QUALIFICATION.md
for the timing order, Gdev tail latency and failure checks.

## Automatic compiled gameplay on PR #5

CLI 0ce5436f and player d0e263ab use wtime rewrite/goose
cd747d7ccd423737ff09cfd5992dc89c4cc44f0f. Linux development launchers
select installed workers for eligible ABI 8 games. Use `PEN_WTIME_AOT=0`
for the interpreter. Gdev and Wchair matched all four Rust-built modules
and the 60-frame recordings and traces of both execution paths.
Keep platform/wtime-round.patch until vector rounding preserves live
x64 registers upstream. Without it, tests/determinism.steps on Gdev
first produced a nonfinite camera coordinate at tick 219 (960×640).
The patched candidate matched Rust Pen for all 901 ticks.

CLI 0a67d5f2 and player 2c5b28ad matched 49 Rust replay traces and all
ten Gdev determinism artifacts. Repeat --script-file to combine the
determinism and rewind steps. Keep the 146-frame paused jump recording
in tests/test_pen_goose.py. Rust 11402b7 loses 38 inputs when writing
this case but replays the Goose file correctly. Check replay limits on
both headless and windowed hosts. See pen-goose/QUALIFICATION.md for
the controlled Wchair fog capture and desktop shortcuts.

CLI 5d0e89e0 and player 164807a7 retain the interpreter's 256 MiB guest
limit on Linux x64 and AArch64. Keep the AArch64 bounded memory64 hunk
in pen-goose/wtime.patch until the upstream executable supports the
same virtual range. With --guest-aot installed, the Gdev checkout ran
1,464 guest and 17 native tests in 347 s via test-squid --jobs 4.
Use PEN_WTIME_AOT=0 to force interpretation. Two speech bubble cases
exceeded 600 s each in that mode.

CLI 34416e91 and player a84e8bb2 supply the linear scene to ordinary
sprites at binding 4. Check run-time scale changes in tests/mesh.py
and preserve the separate previous-filter input. All seven Gdev visuals
passed against fresh Rust Pen 11402b7 captures. Both implementations
fail the stored Gdev goldens, which remain unchanged.

CLI 102a98c3 and player 0aa27482 submit secondary views before the
primary picture. Rebuild the GPU device alongside the host for the new
end-of-view command. Keep camera texture overrides separate from HUD
sprites and per-view histories separate from shared GPU resources.
Use tests/cameras.py through test_gpu.py and test_browser.py --gpu.

Goose wtime is pinned to rewrite/goose 7912b973. Native cd80f0d2 and
portable f58de750 reproduced their ELFs. Linux CLI b3bc1025 matched
Rust Pen 11402b7 across 901 Gdev packet pairs and the final snapshot.

The full browser export includes the embedding and inspection API.
Rebuild the site with the matching player and JS bindings. Chromium
matched all 437 native Gdev packets and the final snapshot with JSPI
enabled and disabled. For browser tests use the current Gdev timeline
coordinates and complete optional command arguments before Enter.

Linux CLI a39260d3 splits full WebGPU exports into a startup archive
and on-demand meshes. Keep the assets tree when deploying. Gdev loaded
seven of 380 meshes in ten frames and matched the eager replay pixels.
Rust Pen with Wasmtime 50.0.4 matched the Goose worker on 120 Gdev
packet pairs and the final snapshot. Rebuild Rust players and their
precompiled games together after the dependency change.

Squid 50d74c64 (compiler 38bc50f2) and plugin 2d2fbeb2 built and ran
the starter from a binary or gzip. Rebuild the plugin with `just plugins`
when switching to this generator. All 17 bundled Squid tests passed
with Ink 226aef8.

Rebuild players that embed the Hi-Z shaders. On Ubuntu's Mesa 25.2.8,
per-invocation mip dimensions restored 33 of 33 visible instances in
the occlusion test. The subsurface reference includes the horizontal
RGBA16F store. Its point-light tolerance remains 0.2%.

The desktop Goose hosts answer platform operations 3 and 4 for display
query and apply. Rebuild the SDL device with the host and regenerate
language bindings. Wchair 456b33e0 selected an 800×600 borderless window
on Xvfb. Both SDL and WebGPU replayed the 25-frame trace exactly.
The saved choice lives in display.json and an explicit --size wins.

Goose wtime `787accac` reproduced the native and portable compiler ELFs.
The CLI `7d9f8adc` matched all 901 Gdev packet pairs and the 10,908-byte
snapshot. With headless overlap the host prepares the next GPU commands
before collecting the prior reply. It waits before starting a new upload
or committing settings. Both 724-frame games kept exact recordings and
traces. Wchair medians fell from 5.22–5.29 to 3.62–4.26 ms in paired
runs. See pen-goose/QUALIFICATION.md for load sensitivity and hashes.

Goose wtime `160d9317` reproduced both compiler ELFs. CLI `2ffbc239`
and player `9f06f697` passed the package checks on native x86-64, QEMU
v2 and v3, AArch64 and Windows under Wine. Rebuild the guest worker
with the CLI for CPU mismatch diagnostics. All ten Gdev determinism
artifacts matched Rust. With Squid `0aed3090` and Ink `24babbb8`,
Gdev `a23e70c4` passed 1,464 guest tests and 17 native tests. Wchair
`b1cb8dbe` passed 82 guest tests.

Rebuild every GPU device and browser host after changing lights.wgsl
and tlas_traversal.wgsl. Both lighting failures reproduced in FXC and
compiled after the update. The Windows GNU test build passed nine
Direct3D 12 tests through Wine. Check WARP independently on GitHub.
Use QEMU 11.1.4 for x86-64 package tests. Ubuntu 24.04's QEMU 8.2
returned ENOSYS for openat2 on Nehalem and Haswell.

Linux CLI `bb3df190` matched 2,676 Rust packet pairs, four snapshots
and four 52-frame console recordings on Gdev `a23e70c4` and Wchair
`b1cb8dbe`. Rebuild the launcher along with the host for plugin pipe
sizing and SOURCE_DATE_EPOCH. Bounce passed scripts/reproducible.sh
with native, guest AOT and browser exports.

Linux CLI `7bb00c17` matched both Rust bug report snapshots and
recordings at frame 8. Build the player together with its launcher.
The shipped Bounce and Gdev launchers passed scripts/smoke.sh on
NVIDIA and Mesa, including all 437 packet pairs per game. For a GPU
package scripts/cold-start.sh now requires a complete rendered frame.

Linux CLI `b0639c8b` checks plugin output before replacing a module.
Player `af589a95` with Binaryen 133 is 17.37 MB against the 19 MB limit.
Bounce and Gdev passed the same smoke and packet checks. The cold GPU
start on Gdev exceeded 8 s under heavy CPU contention. Repeat with
five runs on a quiet machine. Keep measured host loads with the times.

Native Windows WARP at `9b588bd` passed the 274 renderer unit tests
and all eight exposure tests with DXC. It failed the local fog test
at 0.879% after 40 still frames. The limit is 0.3%. The exact history
fetch in both renderers passed the 13 enabled volume tests on
NVIDIA, Mesa and Direct3D 12 under Wine. Both WARP jobs passed the
13 tests at `cb0ac2a` and reproduced the reversed depth weighting of
transparent surfaces.

Linux CLI `79ba495d` and player `1ceaeee7` report the mapped guest
trap site and callers. Rebuild the guest workers, sessions and browser
assets together. The compiled worker instruments guests with embedded
source maps. Set SQUID_INLINING=0 for Wasm offsets in unmapped builds.
The three reference stacks matched Rust with the interpreter and
worker. Node and native session diagnostics matched. The browser
covered JSPI and worker fallback. Tests and identities are in
pen-goose/QUALIFICATION.md.

Linux CLI `282d4577` matched all 2,676 Rust packet pairs and four
snapshots with the interpreter. Its matching player is `11a82c91`. Build with
`--guest-aot` for full checkouts and large individual test modules.
Gdev `a23e70c4` passed all three tests in `tests/interface_speech.sq`
in 89 seconds. Interpreter-only runs still exceed the default deadline
in two cases. See pen-goose/QUALIFICATION.md for timings and identities.

Full checkout runs with `282d4577` passed all 82 Wchair and 1,464 Gdev
guest tests plus 17 native tests. CLI `8835f112` and player `d3d0de85`
use clip W directly on D3D12 for weighted transparency. The depth
ordering case matched Vulkan at shader models 6.0 and 6.8 through
Wine. Both Windows WARP jobs at `6c541ca` passed the eight tests.

The [development CLI](pen-goose/README.md#develop-on-windows-or-macos)
builds alongside the Windows and macOS players with `--cli`. Add
`--guest-aot` for the pinned Goose wtime emitter. Developer tools
use target-native compilers and separate checkout and test workers.
See [the checkout qualifications](pen-goose/QUALIFICATION.md#checkout-cli)
for the Squid path patch, real game identities and Wine results.

Linux CLI `bb760df0` and player `6a7c24fd` staged the Windows CLI
`79d78aeb` and Mac CLIs `57a10f47` (ARM64) and `119fd072` (Intel).
The Windows CLI passed the checkout and package tests under Wine,
including editing and reverting a large test module between runs.

Linux CLI `2822b79a` and player `4b818619` prepare opening images
and compile WebGPU pipelines on Goose workers. The [startup comparison](pen-goose/QUALIFICATION.md#packaged-gpu-startup)
uses the same two packaged guests and a fresh cache per cold/warm pair.
All 69 GPU, eight desktop GPU, six ARM64 and 85 browser checks passed.

Linux CLI `83b41465` packaged Windows baseline player `f1c56e7e`.
The [desktop accessibility checks](pen-goose/QUALIFICATION.md#desktop-accessibility)
cover Linux AT-SPI, Windows adapter activation under Wine and the recorded
slider action. Run the native Windows UI Automation check in CI. VoiceOver
still needs a native Mac check.

Linux desktop sessions follow AT-SPI activation. CLI `3fdc36d6`
packaged players `8f5a2824` (x86-64) and `ff4adf1d` (ARM64). Both
passed the private bus test, including the first slider value after
reconnection. The optimized Windows player `51ad4832` from the AccessKit
checkpoint passed 11 package checks under Wine.

Launcher `a475cfa9` and CLI `3fdc36d6` passed 177 headless and session
checks. See the [guest comparison](pen-goose/QUALIFICATION.md#guest-and-plugin-comparison-on-16-december)
for Gdev, Wchair and the plugin child input reproducer.

Windows and macOS folder exports share the Goose streaming copy routine
with the CLI. [Windows CLI `c8562735`](pen-goose/QUALIFICATION.md#native-folder-exports-on-17-december)
built and ran the 190 MiB baseline player under Wine, checked its store
object and preserved the last good export on a bad player stamp.

[Camera precision](pen-goose/QUALIFICATION.md#camera-precision-on-17-december)
now matches Rust's f32 view-projection product before inversion.
Linux CLI `62325d8e` reduced Gdev differences from 10,091 pixels to
three where five Rust captures agreed. Wchair remained within the
variation between Rust runs. The GPU, desktop GPU, browser, ARM64
and Windows under Wine checks passed.
