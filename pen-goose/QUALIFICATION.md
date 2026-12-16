# Linux x86-64 candidate

These SHA-256 digests identify the tested executables for the current checkpoint.
Both Linux GPU builds use `--ray-query` with wgpu-native v29.0.1.1
(`6aed50955d934ac36049ba8d002034841633ae02`) plus the ray query, display,
pipeline cache and WGSL patches in `platform/` with wgpu-core 30.0.1. The x86-64 run
used an RTX 4080 SUPER. ARM64 tests use QEMU and Mesa software Vulkan.

The display tests supply synthetic surface capabilities and run real GPU
pipelines for extended sRGB, scRGB and HDR10. They check padded readback
rows, sprites, replay and moving shadows. Gdev and Wchair matched the
184-frame Rust recordings and packet traces in both scRGB and HDR10.
A physical HDR monitor remains unverified.

### Visibility and lighting

The Linux CI renderer failure reproduced with Ubuntu 24.04's Mesa
25.2.8 software Vulkan driver and LLVM 20. The occlusion scene has one
wall and 64 cards, half behind the wall. It reported 29 visible
instances where 33 should be visible. Computing mip dimensions
independently for each lane restored all 33 in three trials. Restoring
the original mixed-level texture size query reproduced 29. Both hosts
embed these shaders for instances and meshlets.

The point-light reference includes the horizontal pass's half-float
store before weighting the vertical pass. Worst relative error on Mesa
went from 0.207% to 0.146%, against a 0.2% tolerance. It measured 0.074%
on the RTX 4080 SUPER. The glass test now checks the halo against the
analytic colour within one half-float step. Its previous threshold was
above the expected value of 0.127882.

### Squid plugin and starter

The current Squid component (`2d2fbeb2`) used compiler `38bc50f2` built
from Squid `50d74c64` with `goosew` v2026.6-2. The Goose CLI
(`2e651d26`) created fresh projects with both the executable compiler
and its gzip archive. Each passed all three starter tests, code generation
freshness and project checks. After 15 frames on Vulkan their PNGs and
the PNG from the Rust-created project had the same digest (`0f21257a`).

With Ink `226aef8`, Bounce passed seven guest tests, Citadel four and
Showcase six. The Rust host's generator tests cover both compile-time
bounds diagnostics and the source locations of run-time traps.

### Browser embedding and inspection

The full Gdev export optimized the 7,313,654-byte game module to
3,757,593 bytes. Chromium ran `tests/conformance.steps` through the public
API, both with JSPI and with guest workers. All 437 packets matched the
native reference, as did the final 7,580-byte snapshot. Two noise requests
produced 101 events with digest `25b29823ddf7d625`.

The original browser diagnostics, rendering and semantic tests ran with
both transports. The frame validator returned all 21 expected diagnostics.
The semantic tests compared six answers with native Pen, including an
object restored from a save, then exercised reloads and invalid adapter
data. The embedded canvas at 480×320 and device scale 2 matched native
960×640 RGB from both packaged and loose files. A nested shader include
loaded once and an unused mesh was never requested.

On the full export, the original browser file tests replayed an 84-frame
recording from its link, a URL and a drop to the same packet. The 3,948-byte
save round-tripped through the picker and a drop. The browser and offline
export suites passed with and without JSPI on both compressed and plain hosts.

### WebGPU asset loading

Linux CLI `a39260d3` exported Gdev with 380 individually addressable
meshes. Its 497-entry ZIP reproduced all 669 game files byte for byte
when mounted. The archive loaded at startup shrank from 34,588,672 to
9,675,776 bytes. Over the first ten live frames, the same Chromium
harness requested 52 files totaling 25,805,962 bytes, including seven
meshes. The previous export requested 44 files totaling 47,544,758
bytes. These are uncompressed file sizes on a local server. Startup time
varied across runs. Replaying the same recording produced the same
packet `e00fa75578361ee7` and identical screenshot bytes in both builds.

With JSPI enabled and disabled, the packaged page cached a nested mesh
whose name included spaces, `#`, `%` and `?`. The test reloaded offline,
checked native pixels and verified that an unused mesh was never fetched.

### Camera targets

Linux CLI `102a98c3`, player `0aa27482` and WebGPU device `5628e919`
render secondary views. All 36 RGB pictures from twelve camera sequences at
320×240 matched Rust Pen `11402b7` pixel for pixel on Vulkan. Nine
of these captured three frames from startup. Three moved a camera
after nine warm-up frames because repeat Rust captures of the same
cold scene changed as deferred shaders became available. All five
last-frame captures with overlap and the corresponding replays
matched the continuously captured Rust pictures.

The native camera tests cover a panel and a HUD
sprite sharing one texture name, live feedback across a resize, camera
order, split rectangles, filters, insets, MSAA changes and malformed
requests. The two Chromium execution modes reproduced the native RGB
image with the camera panel and two split views visible together.

### Replay and capture

Linux CLI `0a67d5f2` and player `2c5b28ad` matched Rust Pen `11402b7`
on all 49 traces covering live input, file replay, script composition and
time travel. Of 26 recordings, 25 were byte-identical. With
`wait=140 pause rewind=88 replay=0.5 wait=55`, the Rust recorder skipped
38 retained inputs after the forward jump. The Goose file kept all 146
frames. Both players replayed it to the live hash `96e5c4f1b4e8871c`.

On Gdev `19d031b5` at 960×640, all ten artifacts in the determinism run
matched, including the two 901-frame runs, overlapped rendering, saves,
the combined script files' 1,494 trace entries and the 631-frame replay.
The last replay ended at `edc29d5dbc0c12b3`. Desktop devices `d6348b63`
and `2e90ebb0` were built for SDL and GPU presentation. On an isolated
X11 display, F11 switched a 320×240 window to 640×480 and back. Reports
captured paused, forward, backward and replay positions. A recording
from this session reproduced all 92 frames.

For Wchair `77c6f465`, a fixed stream of 165 render packets at 1280×720
isolated the fog history by turning off film grain and DDGI. Advancing
volumetric fog between screenshots reduced the number of pixels with an
RGB channel more than 24 levels from Rust from 3,843 to 2. Mean absolute
RGB error dropped from 0.226 to 0.001 levels. The maximum difference
was 50. The same Goose player drawing every frame differed by at most
one level. This comparison uses controlled lighting and a single capture.

The seven screenshots stored in Gdev failed on both hosts. In an
isolated copy, CLI `34416e91` passed all seven scenarios against fresh
Rust Pen `11402b7` images at the game's original 0.01 threshold.
The pause menu's ordinary sprite samples the world at binding 4.
Replacing a white fallback with the linear scene reduced mean absolute
RGB error from 1.60835 to 0.000078 on a 0–255 scale. Pixels differing by
more than 24 in any channel fell from 4,230 to zero. Over twelve shots
during the transition the largest channel difference was one. Across
the other six scenarios mean error was at most 0.0067. The checkout's
original goldens were left untouched.

### Guest memory and checkout tests

With CLI `0a67d5f2` the full interpreted Gdev run lost three modules
during memory growth and hit two 600-second deadlines in the speech
bubble tests. An independent guest grew one page at a time. The old
CLI failed by 80 MiB and the player by 64 MiB. CLI `5d0e89e0` and
player `164807a7` retained the written bytes, zeroed new pages up to
256 MiB and returned -1 for the extra page. The AArch64 CLI and player
under QEMU and Windows player under Wine passed the same case. The three
failing module cases also passed separately in the x64 interpreter.

With the compiled worker installed, `pen test-squid --project GAME --jobs 4`
selected Goose wtime automatically. It passed 1,464 guest and 17 native
tests in 347 seconds on an isolated Gdev checkout. The per-test deadline
was unchanged. The two slow cases still require the compiled worker to
finish within that deadline on this machine. The SHA-256 of the sorted
`sha256sum` lines for the 246 `tests/**/*.sq` paths was
`ffb05e4cd67a0798cf2f751534c4c85d8539f051b7867318fe69fafc6f84195c`.
The Squid component SHA-256 was
`306832516cf3f8dbad578b4d73e76ddb9707eed176017440278db5d10818981d`.

### Goose wtime

The native and portable compilers built from `rewrite/goose` at
`7912b973430507f8adb9d516891028201fb8e550` with the patches in
`platform/` reproduced their own ELF files byte for byte. Using the
native compiler with an empty guest cache, Linux CLI `b3bc1025` and
Rust Pen `11402b7` produced 901 identical input packets, 901 identical
output packets and the same 10,908-byte snapshot on Gdev `19d031b5`
with `tests/determinism.steps` at 1280×720. The portable builds passed
the three packaging checks and the Windows player ran under Wine.

### Automatic guest selection

Linux CLI `0ce5436f` and player `d0e263ab` used the Goose wtime branch
at `cd747d7ccd423737ff09cfd5992dc89c4cc44f0f`. The Linux and portable compiler
ELFs reproduced themselves byte for byte. Compiling Gdev, Wchair and
their developer consoles with the composed Squid plugin matched all
four modules built by Rust Pen `11402b7`.

The x64 compiler reused a live scalar register inside SIMD rounding.
On Gdev `19d031b5`, the first rejected camera coordinate was at tick
219 of `tests/determinism.steps` (960×640). The standalone reproducer
failed for all four rounding modes at both vector widths. With the
rounding patch all eight passed. The 901-frame script matched Rust
Pen using Wasmtime on both runs, with overlap and on replay, including
the recording, save and traces. At 1280×720, `pen packets` matched all
901 input and output packets and the final snapshot byte for byte.

These are individual 60-frame simulation runs in milliseconds, as
reported by Pen on a shared machine with warm guest caches. The runs
used `--headless --size 1280x720 --frames 60 --trace FILE --record-input FILE`
with `PEN_KERNELS=0`. They exclude rendering and compiler startup.

| Game | Interpreter (`PEN_WTIME_AOT=0`) | `--game` | `run` | `desktop` | Explicit `--aot` |
| --- | ---: | ---: | ---: | ---: | ---: |
| Gdev | 4,420 | 70 | 70 | 65 | 49 |
| Wchair | 3,059 | 57 | 58 | 54 | 84 |

All ten runs matched their interpreter recordings and packet traces.
A compiler wrapper counted guest builds for cached play, replay, plain
Pen reactors, opt-outs, diagnostics and explicit overrides. A standalone
session loaded in JavaScript without access to the process environment.

### Headless GPU overlap

CLI `4c881a7e` and GPU `466bc68e` ran the 724-frame script below with
`--headless --gpu --aot`, warm caches, host timings and kernels disabled.
Each row used this order on the shared machine, with Rust Pen 11402b7
in the middle. These are medians in milliseconds per frame.

| Game | Serial | `--overlap` | Rust `--overlap` | `--overlap` | Serial |
| --- | ---: | ---: | ---: | ---: | ---: |
| Gdev | 0.845 | 0.760 | 0.454 | 0.774 | 0.801 |
| Wchair | 7.308 | 5.695 | 3.279 | 5.399 | 7.653 |

Wchair's 95th percentile dropped from 12.42–12.88 ms to 8.21–10.44 ms.
Gdev's rose from 1.44–1.50 ms to 1.60–1.73 ms. All recordings and packet
traces matched Rust. Every Goose run submitted 724 frames in order.
Separate runs with `PEN_GPU_SURFACE_LOG=1` deferred 723 replies and
read back pixels twice, on
startup and for the final capture. Enabling GPU pass timestamps also
preserved all 724 submissions, recordings and traces in both games.

NVIDIA and Mesa tests exercised deferred failure followed by another
device request. A separate 59-tick script matched serial output through
screenshots, rewind, save and load, including the final 39-frame replay.

### Loose assets and late loads

CLI `ecc35ef2` and GPU `778940a0` ran the 724-frame script below with
`--gpu --aot`, host timings and warm shader pipelines. With an empty
meshlet cache and no preload hints, Wchair's first complete frame took
2,581 ms, down from 4,425 ms on ffdb7ea. Frame 271 took 218 ms, down
from 579 ms. All 15 meshlet cache files matched byte for byte.

| Wchair with warm geometry | Median | Frame 177 | Frame 271 | Frame 370 |
| --- | ---: | ---: | ---: | ---: |
| Prefetch on, first repeat | 6.85 ms | 27.76 ms | 25.35 ms | 15.69 ms |
| `PEN_ASSET_PREFETCH=0` | 6.87 ms | 38.04 ms | 149.98 ms | 77.69 ms |
| Prefetch on, second repeat | 6.80 ms | 26.55 ms | 24.77 ms | 15.19 ms |

Both repeats used 12 prepared assets occupying 35,651,212 bytes.
Gdev's median was 0.67 ms. The two games retained their Rust recordings
and traces. The 46 captures per game had the same peak errors and pixel
counts above 24 as the material comparison below. A separate comparison
matched native and Wasm decoding of all 460 loose meshes and all 52
eligible Wchair cluster hierarchies. Replacing a prepared mesh or image
with different bytes of the same length rendered the replacement.

The material test uses a quarter-bright mip. NVIDIA, Mesa lavapipe and
Chromium SwiftShader each produced RGB (64, 137, 64). The original
half-bright mip gave (127, 187, 127) on lavapipe and (128, 188, 128)
on the other two drivers. Browser comparison still requires exact RGB.

### Material sampling and contact shadows

The 724-frame run uses the script below. For the image comparison, 46
ticks between frames 115 and 724 also requested a capture at the same
positions on each host. Each game retained its Rust recording and packet
trace. The table counts a pixel once per picture when any color channel
differs from Rust by more than 24 out of 255. Mean error averages all
RGB channels, including identical pixels.

| Game and comparison with Rust 11402b7 | Mean error | Peak | Pixels above 24 |
| --- | ---: | ---: | ---: |
| Gdev, Goose c304211 | 0.001028 | 74 | 807 |
| Gdev, Goose CLI a89609fb with GPU 9fed165f | 0.0000012 | 3 | 0 |
| Wchair, Goose c304211 | 0.17106 | 251 | 10,489 |
| Wchair, Goose CLI a89609fb with GPU 9fed165f | 0.15657 | 59 | 110 |
| Wchair, repeat Rust run | 0.15425 | 22 | 0 |

Without intermediate captures, Gdev's final picture differed by one in
four channels. Wchair's mean and peak were 0.3687 and 19, compared with
0.3637 and 21 between Rust runs. The remaining Wchair outliers in the
46-frame sample occur at high-contrast edges. On frames 165 and 480,
all 127 joint palettes matched Rust byte for byte.

In a separate three-frame test both native hosts sampled 128, 188, 128
from one image at mip level one as color, normal and standalone ORM.
Only a lit material with shadows enabled wrote contact depth. Chromium
matched the native Goose picture with the same texture and caster.

### Streaming geometry

The 724-frame run extends the 184-frame script below with `wait=540`.
It uses guest AOT, 1280×720, `PEN_KERNELS=0`, `PEN_FRAME_TIMES=1`,
warm meshlet caches and a final screenshot. Medians include all 724
host samples. The same guest and script ran on each host.

| Workload | Goose 992ca2b | CLI 2a136e46 with GPU 2583208c | Rust 11402b7 |
| --- | ---: | ---: | ---: |
| Gdev median | 0.79 ms | 0.77 ms | 0.58 ms |
| Wchair median | 6.57 ms | 6.13 ms | 3.84 ms |
| Wchair frame 177 | 109.42 ms | 66.72 ms | 11.01 ms |
| Wchair frame 271 | 223.45 ms | 172.91 ms | 5.86 ms |

Wchair built 35 mesh acceleration structures, down from 94. Frame 271
spent 4.39 ms preparing resources, down from 66.43 ms. Asset decoding
still blocked the frame. Both recordings and traces matched Rust, and
both final images matched the previous Goose build byte for byte. Against
Rust, the mean absolute RGB differences were 0.0014/255 for Gdev and
0.4100/255 for Wchair. Peaks of 66 and 203 exceeded repeat Rust runs
(0 and 21). The largest differences were near the obelisk and the wheel.

With a late-arriving mesh, the hardware and compute paths reproduced
four control pictures exactly. Chromium copied the previous 32 and
192 byte ranges on growth and matched its own control. Comparing the
second live picture with native `--no-settle` gave mean 0.0106/255
and peak 8. The extra headless startup draw changes shadow history.

Receiver `007987d0` and installed player `f9c4de3f` accepted Pen game
launch requests from the Goose sender and Rust Pen `11402b7` over loopback.
The Rust example's two headless frames matched the local player's hash
`8e418562bab40613` through all four packaged entry names. The deterministic
counter guest matched `23501f7a6841d35a` across the same four launches
under Xvfb. Tests also covered a loose bundle, save retention, refusal
without opt-in, an invalid module header, replacing one of two running
games and receiver shutdown. These checks used local playback only.

CLI `fda499ca`, device `b073d1bb` and wgpu-native `2a7ecf10` matched
Rust Pen `11402b7` on 32 WGSL modules with Vulkan disabled. All 181
lines of diagnostics for the 22 invalid shaders matched exactly. The
x86-64 and ARM64 devices returned the same 5,131 bytes. On this fixture
the standalone syntax check caught two errors. The explicit adapter
check with either library also rejected the shader using f16. A separate
test covers a broken include shared by two materials and a successful
recheck after repair.

Three alternating runs with offline Naga validation took a median
1,570 ms for Gdev and 288 ms for Wchair. The Rust medians were 1,313
and 191 ms. All four checks were clean.

For CLI `110c6a6e` and device `e378b0c8`, three alternating Linux runs of
`check --assets-only` measured the following median lint times with Vulkan
disabled. All three configurations returned zero errors and warnings.

| Checkout | Files | CLI alone | With native decoders | Rust Pen `11402b7` |
| --- | ---: | ---: | ---: | ---: |
| Gdev | 656 | 8680 ms | 1476 ms | 1333 ms |
| Wchair | 386 | 598 ms | 231 ms | 195 ms |

Checking both projects with the composed Squid plugin also reproduced
all four game and developer-tool Wasm files from Rust Pen. The invalid
asset fixture gave identical findings in the standalone CLI, the matching
native build and a CLI installation with a stale helper.

The CLI at `11e7b10b` uses `mewhhaha/wtime` revision `7dd38f4322fe64b52f873637844812b2386b3d9a`
from `rewrite/goose` plus the patches in this tree. Both the Linux
and portable compiler rebuilt their own ELFs byte for byte. The x64
tests cover self-assigned SIMD locals across calls in a real
`pen:guest/1` module, and untyped SIMD `drop` and `select` above and
below the standalone compiler's parallel threshold.

On Gdev inputs, the unmodified Direct Wasm and five Binaryen variants
(`-O1`, `-O2`, `-O3`, local coalescing, optimizing inlining) produced
the same 8,388,606 mip bytes as Rust and the same 1,523,554 numeric
grass attributes as the original Goose decoder. The default CLI does
not apply Binaryen to the host. Adding `-O1` raised median Wchair time
from 5.40 to 9.19 ms in a separate `goosew -O2` comparison.

The composed Squid plugin reproduced all four Rust-built modules in the
same source directories. The two 184-frame scripts retained matching
recordings, traces and upload counts. The final images matched the
previous Goose build byte for byte.

With CLI `e05a6cd4` and GPU device `c536e0f9`, a translated quad
ending exactly on a lighting grid plane refreshed 36 probes as in Rust.
The previous order of f32 operations put its corner one float past the
plane and refreshed 37. Gdev and Wchair again matched Rust's recordings,
packet traces and upload counts for all 184 frames. Both final PNGs
matched the previous Goose build.

A separate Wchair comparison logged the moved bounds and probe cells
in Rust 5b4a771 (instrumented binary `5b714b6a`) and Goose. With the
same 50 or 51 warmup draws and asset arrival order, all 184 frames
matched on bounds, marked and visible cells, and probe budgets. Normal
runs load assets asynchronously. The release build had different probe
counts on 12 of 182 reported frames against Rust 11402b7. Two Rust
runs differed on 11. The Wchair mean absolute RGB differences were
0.09965 and 0.0993 respectively on a 0–255 scale.

With CLI `1fd64d05` and device `c536e0f9`, the same Linux executable
ran each game with and without a writable pipeline cache. The driver's
own disk cache was disabled. Warm guest AOT and a 1280×720 headless
viewport gave the following times in seconds to settle.

| Game | No file | Warm file | After Rust saved the same file | Warm Rust 11402b7 |
| --- | ---: | ---: | ---: | ---: |
| Wchair | 5.759 | 1.360 | 1.346 | 1.123 |
| Gdev | 2.882 | 1.294 | 1.315 | 1.453 |

These are single observations. On a two-frame capture Gdev matched
byte for byte. Repeat Wchair captures with the cache varied in up to
three RGB channels by at most two levels. Both 184-frame scripts kept
the previous final PNG, matching Rust recordings, traces and upload
counts. A separate GPU test verified recovery from a truncated file.
The stock v29.0.1.1 GPU library ran Wchair without the extension.

With CLI `227ca266` and GPU device `1b2927f9`, Gdev reached its first
complete frame in 1.30 seconds. The earlier run took 6.66 seconds.
Wchair took 4.75 seconds, down from 5.08 seconds. These are individual
startup measurements with guest AOT at 1280×720. Driver pipeline
compilation accounted for most of Wchair's remaining delay. For each
game the 184-frame recording, trace and upload counters matched Rust
11402b7, and the final PNG matched the previous Goose build byte for
byte. The device test checked bad inputs, decoding while draining
a failed trial, GPU readback and staging isolation between frames.

With CLI `2a098d31` and device `f573d531`, the shared instance buffer
matched the Rust `11402b7` upload byte and write counts on all 184 frames
of each game. Wchair's median upload fell from 58,640 to 7,040 bytes
and Gdev's from 400 to zero. The same 1280×720 script, guest AOT and
two profilers produced byte-identical traces and recordings. Gdev's
final picture differed by one level in four RGB channels. Wchair's
mean absolute error was 0.09965/255. The 182 overlapping GPU reports
matched on all the draw, culling and buffer counters below. Wchair's
probe counts and corresponding ray counts differed on 12 of them.

With just host profiling enabled, two runs in opposite order on the
same device measured 5.94 and 5.75 ms per frame on Wchair before the
change and 5.23 and 5.11 ms after it. Gdev ranged from 1.30 to 1.73 ms
with no consistent change. In a separate 64-instance test, changing
the first and last rows wrote 160 bytes in place of 5,060. Across 20
captures including mixed retained and immediate draws the pixels matched
Rust. Repeating an identical retained update skipped an 80-byte write.

## Earlier rendering measurements

The 1280×720 input script has 184 frames. These measurements used the
CLI `befc92b8` and device `f573d531`. With guest AOT and both
`PEN_FRAME_TIMES` and `PEN_GPU_TIMES` enabled, Gdev and Wchair matched
Rust `11402b7` byte for byte on traces and recordings. Draws, instanced
draws, instance counts, triangles and shadow faces matched on all 182
frames the Rust host reported in each run. Gdev differed by one level
in four final RGB channels. Wchair's mean absolute difference was
0.1004/255, compared with 0.0993/255 between Rust captures.

Host medians below use only `frame N` totals after the first ten frames.
GPU samples cover work on the device and can arrive on a later frame.

| Game | Rust | Goose |
| --- | ---: | ---: |
| Gdev | 0.80 ms | 1.46 ms |
| Wchair | 3.18 ms | 6.04 ms |

The Wchair median GPU time was 3.17 ms against Rust's 3.14 ms. On
both games all 182 shared frames agreed on culling, resident instance
slots, cluster and ray instance buffer sizes, upload bytes and transformed
instances. Wchair's DDGI probe count differed by at most 13 on 17 frames.
A second Rust run also differed on 11 frames as assets arrived. The 12
local-light captures at 320×240 matched Rust exactly, including packet
reordering, map resizing, moving casters and the 256-light cell limit.

With only host profiling, batching meshlet commands and sharing uniform
uploads took Wchair from 7.08 to 5.47–5.79 ms. Adding GPU timestamps
initially cost 11.51 ms per frame in total. Reading completed samples
asynchronously reduced that to 5.71–6.27 ms. In a separate Xvfb run
at 513×301 with both profilers, GPU readbacks fell from 45 to zero
over 45 Wchair frames. Median host time fell from 17.11 to 6.33 ms.
The recording and trace stayed identical.

```text
39c25b844fbaf7cb5b2f4fb1f21976c5e3d62607d8822f8770e318c8f99ba127  wtime-aot
cd80f0d25dcab779badaebbc1d332cd11493aa629a047edb3f53d544ad2cdec2  wtime-aot.elf
17da7469c25545c6fc6adba1cb13d05c7a0ac2788d4c9b55bad0a91307b119e8  pen
2e651d264a17e1d61bc0129731b2c41083492a20c087d87bc5f1bbeb0c456115  pen-bin
48341ecb13c4b2ce9a1a6d889e0dbdec8bc3ce3d80fbd91694eedfe5131c7670  session-bin
52f9b665a45351f6d88427f48660a27e49d32f354c2174c785e7704f0ce38ae4  session.wasm
b5db73cee6154593357cc31b1835ad9c9549f51254a9697ba9e7fc4244d46cb4  pen-socket
0e4cc66c34f0d308a6af847643144fb48f6c4e0064f03c77c84a5d47ba1530fc  pen-access
8d17d8f38ac5cb00c00f2835c5efc16c1bbae4c18bdba1ecb2c86a2185031048  access.sh
e7b7c79321d6517f922aa775ad2021cddc9c80b9bdffa754f62b91cfd8f28f0c  aot.sh
ee0fe667190fc1bba5979ad395954fb14bca941159964d0dbb7dc28a65c779bf  pen-audio
2186ee67d59a737175701f60e2b5a7102728d2b3b4766fed6b4317bd300848bf  player-bin
bec91dc2f2a6df1265e05409bedf1d1fc011d71ab68f498de701a8f95bb051d9  browser/player.wasm
9f8e30fc058ad69322be0f2a3d025115bc881138635c972cf37fc6b6b719d7ec  browser/player_compact.wasm
a769e438fa36436847e190cd30157a5b9a6a4ff74272c8cb1ec941028c387116  browser/player_2d.wasm
404a73173e9cdd7f8c3fc51b82027044b92ec812ee7705c601f49ce200f36f2f  browser/pen_web.js
dc6f0bc2d82043407dda64105a1456019fcc9176d955c0178e40b13c19a431b8  browser/pen_web_bg.wasm
9f62ec1ae2915a5e5c9743ca7a917f83fbb755557cb08f8a90e0db1ec2dc5b4f  browser/player.js
6725b579ae4723bf59a9739e9bbed12d90012ce65bcd87d1d4c99738345901c8  browser/loose.js
6ec4f9e50db0c044996367bfc486967d3763225561d89eb760a37fb02fecf75f  browser/webgpu.js
9a4721236ac4c5e45e36bde729549357424147ae2d391e5d32fecdd30fea31b0  browser/kernels.js
4058a0a8af67bb18c63668bf2b1276fafb33040025fc76bb695a38a8a2810334  browser/engine.js
49d34dfc5ebec5ab6f62166656dc96adb12d9589d7e263a8129c1ad549c00130  browser/device.js
1948336c831a73b6f5bcbbe8f4f4dda8049ceec37f4c75a83e6ace70bbd3fe94  browser/device_worker.js
3f7ea376433f739aee210acd3e781c320f68676fb4e6dc1d9721a25e7729f5bd  browser/calls.js
49a231bbdf0eafadb7297e8519e8a23e0063ee0615426d102c847e9c65ff3856  browser/call_worker.js
f6529d70c868cf49c9f5108da606368327f06ac9b51bd4a0ce515f51016fc395  browser/sound.js
9067a1719d26c29ab296196abf762b386cb410640e0902e29ee1eff4ffccb476  browser/speaker.js
291903f9ca16c83fef5979c60069d0043ce24f926cb7a5ea77a9529b27f51e54  browser/storage.js
a2cbe22c645268508f42ea51b40437f537275a97d9b11ca34da714999f640794  browser/accessibility.js
7eec2f6e7a79612bf9b84479e21e7d9046b2b90857feda0239d5df8929d6473b  browser/index.html
79675dbed8ded24ee8458251b3c86ac2b9dba038a36a296301003d152b561c91  pen-window
9e5125113828af950f38dc29f35d23769070990351b167c1e6887ba6da4a0062  pen-gpu
40844a5832ed08e69b9ab208017c3afcf2b3129ed0eb56a3410c002ade7a1ecb  pen-window-gpu
53732de67a8a6411ecc6118671c198e40b6c927b3721e1be6bd251c63ca073e1  libpen-gpu-callbacks.so
2a7ecf10f64d95bc4be62f3da9efdb872b3a68db4fb255ba9d9c7f8d2b8ec7e7  libwgpu_native.so
c79ab8ddc5ad01d82e3b32571e4e121eb619c4d53d1dd2ea6d578bff3edd2bdd  test-aot
3ee2060808e3b60a05442f65cb742c980b8d370765fc0285dcd4fd43d2eae76e  pen-guest
513b43396369b857df1cb5ebda1a722080f1216497e725730aa5c441473d868c  libpen-aot-callback.so
```

# Linux AArch64 candidate

Cross-built on x86-64. The player and packaged devices ran under QEMU user emulation with Debian 12 libraries and Mesa lavapipe.

```text
35851b62a918603755c7e22a83157e1198500ce3378150b8d0b75cf87ecac971  aarch64/pen-bin
44a2ea5a6f0430646ecf09f7c1c47a69bbb4413c6856040517cd893f468dbaa4  aarch64/player-bin
b8a7978bff2adc0bdabdaa79198c3131356b8a97193f3750cc3ef562ad04712c  aarch64/pen-window
3b287855d271aa4d7d90ad513a684a4998dae8083b1bdeda2ff185b4d9cb5542  aarch64/pen-access
1f497440f1586126a1e318170b211051ef83d9f5167bc0dc4ba3d9234c8c1004  aarch64/pen-audio
34b91aef25340f8f1ff67cc6787d64cb25a308f945aa8fb2cd3f4164ffc73f3a  aarch64/pen-socket
ca1345f925287958379cdd7a7b3ce87bace37e4d7c3363f4f5a15ab38423d4aa  aarch64/pen-guest
9242a7938c4d4e1a35ea04bab3a113f0c4e96d2e119e61aa46c153f791872eb2  aarch64/libpen-aot-callback.so
c672731b22dd77dbef847cd3c56c560d064135107e18ed0997661bbbbdf0c54c  aarch64/pen-gpu
06a691a672dfad600d10ee1a193f6b7870d9dfd4c332715bb5ee88f802a70054  aarch64/pen-window-gpu
0999281eb2458de11d43d01a6c05587c58dcd01855768bde831db8eb3075c354  aarch64/libpen-gpu-callbacks.so
d82357a1a53c4d9b0eb90d0b3c1cd75526789d841626d67c786f47c3ef3335e1  aarch64/libwgpu_native.so
e7b7c79321d6517f922aa775ad2021cddc9c80b9bdffa754f62b91cfd8f28f0c  aarch64/aot.sh
17da7469c25545c6fc6adba1cb13d05c7a0ac2788d4c9b55bad0a91307b119e8  aarch64/pen
6aab784668da36877208ea1650240f7764e6bed3839e19b320cd90be0e31556b  aarch64/play
```

# Windows and macOS players

These cross-builds used `--desktop --gpu --guest-aot --network`. Windows
and macOS ARM64 also used `--baseline`. Intel macOS used the optimized
build. All three used Zig 0.17.0 and the Goose wtime compiler at `7912b973` with the SIMD, process and
guest patches in `platform/`. The portable compiler ELF SHA-256 is
`f58de750e27bcc8ab3ee37cc434c2ab2c968ae5f67c0df7994b93ce8a7d3708b`.
The same player Wasm went into each build. Local package checks include
architecture, library compatibility, archive contents, the macOS property
list and preservation of the prior output on failure. Windows execution
under Wine covered recordings, PCM and Opus output and Vulkan capture.
The interpreter packages passed on native Windows and both Mac
architectures at `381c657` with SDL, replay, software pixels, platform
reporting, PCM and Opus. That Mac runner did not advertise Metal.
The native Windows and Mac CI jobs at `be1706a` passed compiled guest
loading, spare-worker restore, replay, changed-module rejection and
both audio fixtures on Windows x64, macOS ARM64 and macOS x64.

The Windows kernel fixture under Wine reported 42, 51, 55 with two
workers and 42, 51, 64 with three. Headless replay used the recorded
answers with workers disabled and matched the live packet hash.

Windows AOT under Wine also passed save/restore with a spare worker,
replay and a changed-module rejection. The optimized Gdev and Wchair
packages matched the Linux Rust reference at `11402b7` byte for byte
on 184 scripted input frames and packet traces. At 1280×720, final
mean absolute RGB differences were 0.00020 and 0.10486 on a scale of
0–255 (peaks 12 and 194). These measurements used the baseline player,
the optimized game Wasm and the GPU path. They do not measure native
Windows speed.

```text
b92dd4d9e0d47afc21a3ee3c79fa3623bb3d40251b79eef6e5b631fdbe435349  gdev/game/game.wasm
e8e4b468d1df3e874ae2a13c003c9e14815a9b2eddbb2314ccda03c9766ada93  gdev/guest.dll
633f1a02598299de74de43e2549dfcc4e89cbc95427a4d6fdf17f0883a40d8b9  wchair/game/game.wasm
ed378088154cb0ae8a1f088b973cfab335c6f54b29f703c4a4a0040e7aefc930  wchair/guest.dll
```

The local Steamworks fixture uses the SDK's platform packing. Under
Wine, all ten Workshop replies matched Linux, including an ID above
2⁶³. The same test checked the launch decision, controller values,
overlay focus, achievements, stats and replay without a Steam client.

Windows and Linux packaged players agreed on 90 scripted frames via
both direct UDP and a TCP relay. Two late viewers joined a Windows
broadcast from frames 30 and 330 and matched frame 390. A separate
360-frame run under Wine matched the two UDP recordings and the final
packet hash after WebSocket playback. All traffic used loopback.

Windows under Wine recorded a 29.97 fps MP4 with stereo AAC, a muted
WebM replay and a Matroska movie with a decoded Opus voice. Decoding the
files with FFmpeg checked the video frames, padding and channel levels.
A failed replacement kept the previous movie and removed staging files.

The Intel macOS test on `0f3f2b2` timed out after 30 seconds on the first
launch of a copy of the quick build in the report fixture. The Windows
and native ARM64 macOS runs passed. With the same player Wasm
`5ad8e5dca7a8b9fc6164ebfa9ce49cb63bc0e0d365c5568717842387a1e518f3`,
the quick Intel executable was 169,712,668 bytes. The old optimized build
took 569 s and produced 64,894,541 bytes. Isolating generated functions
over 2 MB, including the entry point, took 216 s and produced 66,897,931
bytes (`05ab2c1fae354ea274f83adb69b47c6226a51f9609fad18f36ba6ca13ee275ad`).
These were one-off four-job cross-builds on a shared Linux host, with
overlapping runs and a warm Zig cache. The smaller build passed the
macOS package and patch tests on Linux. CI uses the optimized Intel
player with the same launch deadlines.

With player Wasm `12a5ca9e`, three link orders overflowed ARM64 branch
relocations at 129 MiB of code. The baseline build optimized 20 of 63
objects, reducing code to 101 MiB. All three orders linked. The ARM64
player `1a70d213` passed the package and patch tests on Linux.

For a separate Windows startup comparison, the quick build at `be1706a`
(`0045bccb9d2a637bee30a95e4bbe3b2be2d7170f66c95a16be7ab0e8a904babc`)
was 195,074,560 bytes. The default optimized build at `d69f81d`
(`0ca2f94530776a7f301b4376389e3744f8b288d48e67c12ff85a6626bc926645`)
was 67,787,776 bytes. The guest libraries matched byte for byte and
networking was idle. In an eight-frame 1280×720 GPU run under Wine,
time to the first complete frame fell from 87.15 to 12.51 s for Gdev
and 72.80 to 20.36 s for Wchair. The eight-frame captures differed
by one channel value of one pixel in Wchair. A separate 184-frame run
matched the quick build's final PNGs and the Rust recordings and traces
for both games. These are individual runs with warmed caches on a
shared machine. Use the optimized build for shipping.

Windows under Wine used curl 8.24.0 with a loopback HTTP receiver.
An HTTP 503 left the failed and later reports queued. Withdrawing
consent while a request was in flight prevented the next transmission.
The test also checked duplicate consent fields, disabled delivery,
replay, crash retention and deferral of summaries generated during play.

The Windows backend commits individual Wasm pages on demand. A 20-frame audio run under Wine committed 577 pages (36.1 MiB)
in a 27.4 GiB linear address range.

```text
b60d8c01840c69b2b904a6b2d5e7ed6edbf93c31734ed8c690765878db6ae23d  windows/player.wasm
f8d28436e73d58f542346d6dff9388b265d4161b503da86cb73cdc47e30596aa  windows/pen-guest.exe
9e2bb87466e3a4f991bc7a9eb845cb2574957fe748075b48301e1530ae8c1512  windows/pen-socket.exe
e7a203037a8716b39eef2884d202c121b7d8aaef6ae119c48d04a878a7502bd3  windows/pen-aot-callback.dll
db5c8fd70869f9875ba5455da134b717c9b2629c6682258bff807f2c16f44487  windows/player.exe
14a98fbd3fd111cc8f2c47e60e1fe47329c81f7c89e0e1f7b308f297a3bf28dd  windows/pen-window.exe
f9ae6b1967210f3dcfe0b55301a4aff2c86a987516c8381b1a7ef356df4ea3ff  windows/pen-window-gpu.exe
b37740a72a7a9706216df9f0134894bb7a850b356fd149398c67d874cbcfacb4  windows/SDL2.dll
4367662eb280bc7a777e0d81edd8450893e75ffb414bfd6b8443260f41ae2d87  windows/libopusfile-0.dll
61da1bec4f888a20253d42b535f2952c51d8e9fd24efbc687318c2d20d139262  windows/wgpu_native.dll
7c80db34433e3a98a1790ef14372b38276d74ca02775bf85117519b8f19008f4  windows/pen-gpu-callbacks.dll
b60d8c01840c69b2b904a6b2d5e7ed6edbf93c31734ed8c690765878db6ae23d  macos-arm64/player.wasm
24c22de68838cde966ec843cacf7c21d5b188c8205c2ce015972d075df0382c3  macos-arm64/pen-guest
1fa1e0a7bd202787a52308c617300320aa2393c26f8d489685ed2c3e6a0378e6  macos-arm64/pen-socket
97402b80b779d26411c46e22f05f022bda84dd6b6cc8168bae62f3985579f81a  macos-arm64/libpen-aot-callback.dylib
56cbf6b086cb95a2d4e2aebe50cadd1138fde520706709e685ee978b53bb5fe6  macos-arm64/player
f15688174ade5266919f29bd0fb067048bc023e7d991b04a11feb559f780593e  macos-arm64/pen-window
a5e2a3bca155e874ea1564c3b689119e7f468db77cc5947b95e69b6fb5124807  macos-arm64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-arm64/SDL2
5bce383d136f8b86fe78a1d18307d517fccfcd343ab28c9ce4e1f5733af7e793  macos-arm64/libopusfile.dylib
e72e8f1777dd0315bfee91c6b7e7b105234d5c1cc1621db4cf92ffee2ac2ae32  macos-arm64/libwgpu_native.dylib
0faace2d763ed1eefb18b82474937510640429c6c77f0886c0110039f8fd3adb  macos-arm64/libpen-gpu-callbacks.dylib
b60d8c01840c69b2b904a6b2d5e7ed6edbf93c31734ed8c690765878db6ae23d  macos-x64/player.wasm
f6c9f5507275dec26653251c23ba2e811ec07ff6e85c61b81b6772c2b2bdb636  macos-x64/pen-guest
58569d63ab073a91bfee7e43e6865e99be71297767d953028abde04a2c006563  macos-x64/pen-socket
d1389be50d398682691a042476a0d43bc8acb39493fc47d720735e29b36e1a43  macos-x64/libpen-aot-callback.dylib
132ae54252250baca8da3dcbb8fb9ce442cb004e0cf360f122604626eb66e868  macos-x64/player
45fe35c9fb97863543f7f286ca43e7c7ecc4840db9e0eab34b8703a45640b93f  macos-x64/pen-window
f444d15b50d4340c0a59a75d5e03d252bfbd99045aafcd6b1dab59d01b443933  macos-x64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-x64/SDL2
43a79c9ddbe18f1864e6d3b3bfdd193192992fca528e910c58895c1a9aea798a  macos-x64/libopusfile.dylib
d5175b3c0675e7f66b677a7c28537ff260a698c82fff96179247cd9c9dec6c8d  macos-x64/libwgpu_native.dylib
a3d93c59d4aa36c68e299d4e6e41540b4662dd179f660ff70da0b1c0a4a4141c  macos-x64/libpen-gpu-callbacks.dylib
```
