# Linux x86-64 candidate

The digests below identify the build with Linux CLI `8835f112` and
player `d3d0de85`. Individual measurements name the candidates tested.
Both Linux GPU builds use `--ray-query` with wgpu-native v29.0.1.1
(`6aed50955d934ac36049ba8d002034841633ae02`) plus the ray query, display,
pipeline cache and WGSL patches in `platform/` with wgpu-core 30.0.1. The x86-64 run
used an RTX 4080 SUPER. ARM64 tests use QEMU and Mesa software Vulkan.

The display tests supply synthetic surface capabilities and run real GPU
pipelines for extended sRGB, scRGB and HDR10. They check padded readback
rows, sprites, replay and moving shadows. Gdev and Wchair matched the
184-frame Rust recordings and packet traces in both scRGB and HDR10.
A physical HDR monitor remains unverified.

### Desktop display modes

Wchair (`456b33e0596b591a690410b802e417a3b552978a4fad81b1ef40d059b9d28407`)
opened its settings in Xvfb on a 1280×720 desktop. With a 480×320 logical
viewport it queried the display, chose an 800×600 borderless window and
queried again. SDL and WebGPU recorded the same 25 input and output hashes,
ending at `efdfca5e78028811`. Each replay reproduced its trace and left
the saved display choice alone. Software images matched exactly. WebGPU
windowed replays with direct and copied presentation matched the live PNG.
The offscreen GPU replay differed by at most one level per colour channel
on 326 of 153,600 pixels. The automated test also switches to fullscreen,
rejects unavailable modes, restores a saved choice and checks an explicit
launch size on both desktop backends.

### Visibility and lighting

The Linux CI renderer failure reproduced with Ubuntu 24.04's Mesa
25.2.8 software Vulkan driver and LLVM 20. The occlusion scene has one
wall and 64 cards, half behind the wall. It reported 29 visible
instances where 33 should be visible. Computing mip dimensions
independently for each lane restored all 33 in three trials. Restoring
the original mixed-level texture size query reproduced 29. Both hosts
embed these shaders for instances and meshlets. Both debug and release
`pen-render` runs on that driver passed 406 tests with seven ignored.

The point-light reference includes the horizontal pass's half-float
store before weighting the vertical pass. Worst relative error on Mesa
went from 0.207% to 0.146%, against a 0.2% tolerance. It measured 0.074%
on the RTX 4080 SUPER. The glass test now checks the halo against the
analytic colour within one half-float step. Its previous threshold was
above the expected value of 0.127882.

### Direct3D shader compilation

With Naga 30.0.1 and the x64 FXC library `4432bbd1` under Wine, both
lighting compatibility shaders reproduced X3550 and X3511 on the
indexed write to `forms`. Both compiled after the lobe accumulator
switched to named components. The software traversal previously
allocated 26 indexable arrays when FXC inlined all the ray calls.
Using invocation-private stacks cut the count to four. It reduced
indexed registers from 676 to 104 per thread and removed warning X4714.
The compiled ray shader shrank from 225,376 to 211,296 bytes.

The Windows GNU renderer passed nine ray and surface tests through
Direct3D 12 under Wine with vkd3d. That driver also passed the three
original ray tests. Windows WARP needs its own check. Linux passed
406 renderer tests on Mesa 25.2.8 with seven ignored. The NVIDIA run
passed 274 unit tests with three ignored after preloading the driver’s
TLS library to avoid exhausting glibc's static TLS block when loading
the driver repeatedly. All 68 native GPU checks passed with the revised
shaders, Linux CLI `dd445c5f` and WebGPU device `d536e59d`.

The subsequent ray shader shares the secondary traversal between
ambient occlusion, reflections and diffuse bounce. It also shares
visibility tests between the sun and local lights and samples the
two probe cascades from one loop. FXC output fell from 211,296 to
102,512 bytes. Combining the random seed multipliers in the first
trial changed 3,747 half-float components on NVIDIA. Preserving each
effect's original seed expression restored exact results. The three
ray cases matched all 94,208 components of 23 textures on both NVIDIA
and Mesa. All nine Windows ray and surface tests passed with vkd3d,
and the 68 Goose GPU tests passed with Linux CLI `49c99e4f`. On GitHub's Windows WARP runner
the three ray tests passed at `8d61e03`. FXC still gave implausible
colors for the combined lighting test, including 103.53 in the green
channel where the reference path returned −0.60 for case zero.

Under Wine, Microsoft's DXC v1.10.2611 compiled the ray shader to
50,300 bytes using 0.51 CPU seconds, against 102,512 bytes and 16.95 CPU
seconds for FXC. In the zero-weight material test, DXC optimized two
inlined copies of the same lighting code differently for 593 of 1,200
inputs. Evaluating adjacent inputs with a single shader invocation per
material and a runtime weight restored bit equality under both skies.
A positive coat weight also has to produce a visible change. The shadow
test now waits for the independent inset and opaque pipelines to finish
within the original timeout. The Windows GNU test binary passed 274
renderer unit tests with DXC and vkd3d-proton under Wine, with three
ignored. Native Windows WARP passed those 274 tests on `484f5c2` and
the packaged Goose player passed its offscreen and SDL pixel checks.

DXC read the bloom shader label as a path. This broke four of eight
exposure tests on WARP and reproduced on the first firefly test under
Wine. After removing the colon, all eight passed on NVIDIA Vulkan,
Mesa software Vulkan and Direct3D 12 under Wine with vkd3d-proton
and `VKD3D_SHADER_MODEL=6_8`. With the experimental 6.9 path on the
same GPU, two grading tests returned grayscale with either label.
Both passed at shader models 6.8 and 6.0 with the same executable.
At `9b588bd` both native Windows jobs passed the eight exposure tests.
They also reported the same error in the local fog test. After 40
frames with a still camera, an emissive ellipsoid differed by 0.879%
in its core, over the 0.3% limit. The same test under Wine gave 0.07%.

Both renderers now read the exact history cell when the grid and
projection stay fixed. A separate diagnostic offset the filtered
depth by 1/256 of a cell. On NVIDIA, the worst error in the 22 core
cells reached 1.53% with the old shader. The exact fetch kept it at
0.07%. With no offset both shaders gave 0.07%. All 13 enabled Rust
volumetrics tests passed on NVIDIA, Mesa and Direct3D 12 under Wine,
including changes in lighting, movement and cuts. One test was ignored.
Both native Windows jobs at `cb0ac2a` passed the 13 enabled volume
tests and the 274 renderer unit tests.

### Transparent surfaces

The same WARP jobs returned RGBA (135, 86, 253, 255) for near red
glass over far blue. Direct3D 12 under Wine gave that exact pixel.
Vulkan returned (252, 65, 209, 255) and gave the first result when
the depths were swapped. Swapping draw order had no effect. Removing
the weight made the two backends agree. DXC output and the translated
shader showed that Direct3D 12 was already supplying clip W to the
fragment shader. Taking the reciprocal again reversed depth weighting.

Both hosts now select that part of the weighted transparency shader
when creating the pipeline. Near red, near blue and equal depth in both
draw orders matched the Vulkan reference at shader models 6.0 and 6.8
under Wine. All eight Rust wired pipeline tests passed on NVIDIA, Mesa
and Direct3D 12 at shader model 6.8. In the Goose fixture the centre
pixel changed from RGB (47, 0, 144) to (144, 0, 47) on Direct3D 12.
Both draw orders matched the entire Vulkan PNG. The portable suite
also checks the near colour in the packaged player. Windows player
`e2a621d6` passed that case and the other ten portable checks under
Wine. It is 14,717,440 bytes against the 15 MB budget. Verify this
change on WARP independently.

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

### Guest backtraces

For names, indices and signed source position deltas, the reference
was Rust Pen with `PEN_WTIME_AOT=0 SQUID_INLINING=0`. Three small guests
trapped in a nested function, in an unnamed function and on division.
The interpreter and compiled worker in test CLI `79ba495d` matched all
six stacks, including the original byte offsets and both source lines.
The worker also matched the first 65 interpreter frames at a trap inside
78 recursive calls. Traps after unwinding had the original callers.

Node's session host and the native session worker gave identical
diagnostics. Headless Chromium reported the mapped site on the page
and in the console both with JSPI and with the worker fallback.
The Linux x86-64 player with these diagnostics is 17,623,938 bytes
and the Windows x64 player (`c5d60873`) is 14,715,392 bytes. Both
passed their release size checks. The Windows build passed ten checks
under Wine, including the original source position in a compiled
caller's frame. Its offscreen WebGPU image matched Linux byte for byte.
Both macOS builds passed package preparation and patch checks on Linux.

For a separate overhead check, we added an embedded map with one
position to each real game without changing its code. Both games
matched the same 437 input and output packet pairs, extensions, schema
and final snapshot as Rust. A 640-frame benchmark with three runs per
configuration compared pre-instrumented guests. On Gdev, two runs in
opposite order gave median tick times of 0.145–0.146 ms without
instrumentation, 0.198–0.202 ms with the general stack, and 0.174–0.181
ms using fixed slots for up to four levels of direct calls. The
corresponding Wchair medians were 0.185–0.199, 0.227–0.242 and
0.217–0.223 ms. These timings exclude compilation and GPU rendering.
The ordinary builds of both games have names but no map and incur no
worker instrumentation unless `SQUID_INLINING=0` is requested.

### Guest memory and checkout tests

CLI `282d4577` ran all three Gdev `a23e70c4` speech tests in 89.0 seconds
with `test-squid --jobs 1 --project GAME tests/interface_speech.sq`.
The checkout used the installed Goose wtime worker and the normal
600-second deadline. In an earlier paired run the same file took
82.7 seconds with the candidate and 46.7 seconds with Rust Pen.
User CPU time was 40.7 and 27.9 seconds respectively. Machine load
varied. A sampled interpreter run without a deadline counted
117,536,004,070 instructions and used 874.6 CPU seconds in just one
of the two long cases. Both cases exceeded the interpreter deadline.

The interpreter now keeps a stack cursor across numeric and control
instructions. Two paired runs of `bench --frames 240 --runs 2` with
automatic compilation off gave the following user CPU times, in
seconds. The order was reversed in the second pair.

| Guest | Previous interpreter | New interpreter |
| --- | --- | --- |
| Gdev | 11.852, 11.530 | 5.715, 5.764 |
| Wchair | 12.316, 12.379 | 7.319, 7.110 |

With automatic compilation off, `282d4577` matched all 2,676 Rust
input and output packet pairs, four snapshots, schemas and extension
records. The interpreter and compiled worker both matched all three
reference backtraces. The checkout tests also exercise cold and warm
builds, a changed module, an interpreter override and cache repair.
A separate full checkout run with the same CLI and default guest
selection passed all 82 Wchair tests at `b1cb8dbe` and all 1,464 Gdev
guest tests and 17 native tests at `a23e70c4`.

A focused ARM64 test under QEMU grew a heap to the limit, checked
preserved writes and zeroes, and tried one extra page. Filling new
memory byte by byte in `097d3f9f` took 53.3 s elapsed and 22.3 s of
user CPU. Copying a zero page in `9e3b0f73` took 5.2 and 5.5 s elapsed,
both 2.3 s of user CPU. All three checks used the original deadline.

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
`160d93173f8b5067013de6901a7e3cde5453629e` with the patches in
`platform/` reproduced their own ELF files byte for byte. Using the
native compiler with an empty guest cache, Linux CLI `2ffbc239` and
Rust Pen `11402b7` produced 901 identical input packets, 901 identical
output packets and the same 10,908-byte snapshot on Gdev `19d031b5`
with `tests/determinism.steps` at 1280×720. The portable builds passed
the three packaging checks and the Windows player ran under Wine.

The native run with Gdev `19d031b5` also matched Rust for all ten
determinism artifacts, including the 1,416-frame trip through history
and its 631-frame replay. Both ended at `edc29d5dbc0c12b3`.

With Squid `0aed3090`, Ink `24babbb8` and the Squid plugin
`2d2fbeb25ae78ff124edc5b4f7416d4ba1db7a28f73168bdcb550fac36b7568d`,
the CLI rebuilt both games and their developer tools. Gdev `a23e70c4`
passed 1,464 guest and 17 native tests. Wchair `b1cb8dbe` passed
82 guest tests. The checkouts came from complete Git archives.

### Plugin output and Linux player size

The compiler checks every Wasm body before publishing an artifact. This
path shares the interpreter's decoder and skips emission of executable
instructions. CLI `b0639c8b` kept the last good module on seven malformed
bodies. The previous compiler published four of those, including a missing
terminator and a second `else`. The interpreter produced identical code
before and after the change on seven modules covering the two games and
their tools, the CLI and the optimized Bounce and Gdev guests.

Median elapsed milliseconds for unchanged projects on the revisions
listed under checkout builds, alternating the command order. The
standalone compile had seven repetitions. The three-frame 960 × 640
GPU run with the overlay had four. Both Goose builds used guest AOT.

| Operation | Original `7bb00c17` | Decoder trial `651a4072` | Rust `faf1afc1` |
| --- | ---: | ---: | ---: |
| Gdev compile | 298.3 | 216.5 | — |
| Wchair compile | 181.1 | 143.6 | — |
| Gdev project run | 1,784.2 | 1,703.0 | 1,864.6 |
| Wchair project run | 2,028.7 | 1,943.3 | 1,604.8 |

Game and tool hashes and modification times stayed fixed. Input
recordings and traces matched Rust. Rust has no standalone compile command.

The Linux player shares the session loop between desktop and headless
play. With Binaryen 133, `af589a95` is 17,369,984 bytes, down 26.9% from
`f74fefd2` and within the 19 MB limit. Full `wasm-opt -Oz` on the host
raised Gdev's 437-frame packet run from 359 to 538 ms. With only the
selected passes in the shared loop trial, four alternating runs gave
373 to 359 ms for Gdev and 70 to 71 ms for Bounce. Both games matched
all 437 Rust packet pairs, extension records and final snapshots.

Both packaged games passed the NVIDIA and Mesa 25.2.8 software Vulkan
smoke tests. The Gdev package measured 93.02 MB with a 36.83 MB game,
below the 160 MB and 110 MB limits. Bounce measured 45.44 MB in total.
All desktop, renderer, session, ARM64 and browser checks passed on this
candidate. Wine ran the Windows player including WebGPU, network, guest
AOT, recording and replay. Both macOS exports passed the file checks.

The cold-start budget depends on CPU availability. On the earlier
`f74fefd2` build, the median across five full GPU launches with a lighter
load was 3,294 ms cold and 1,468 ms warm. One run of `af589a95` with
a load average over 50 on 16 logical processors took 22,388 ms cold.
Its first simulation frame arrived at 1,178 ms and its first complete
GPU frame at 21,869 ms. With a one-minute load average near 6, the
same `af589a95` package took 3,345 ms cold and 1,507 ms warm (medians
of five). The cold-start gate measured the first complete frame and
passed the 8,000 ms budget on the quieter machine.

### Packaged players and bug reports

With Linux CLI `7bb00c17`, both Gdev `a23e70c4` and Wchair `b1cb8dbe`
produced the same 52-frame traces and recordings as Rust Pen. The bug
reports at frame 8 contained byte-identical `state.bin` and
`recording.penrec`. The console displayed both compiler messages, compile
times and the restore summary. Timing digits differ from Rust. The remote
log test sent 4,103 messages and checked 2,000 retained lines, pagination,
Unicode and a long diagnostic in the report.

The named launchers for Linux player `f74fefd2` ran from outside the
installation with explicit paths. Both Bounce and Gdev passed
`scripts/smoke.sh` on NVIDIA and Mesa 25.2.8 software Vulkan. Each
exported 437 input and output packet pairs, extension records, schema
and final snapshot identical to Rust's. The four-frame packaged test
also matched Linux on AArch64 under QEMU and Windows under Wine.
Both macOS exports passed the file and update checks on Linux.

An earlier cold-start measurement stopped after simulation. The script
now requires a complete GPU frame for a GPU package. In a paired Gdev run
with separate empty caches under heavy CPU contention, the Goose process
tree took 12.43 s elapsed (5.79 CPU seconds) and Rust 39.03 s (49.75 CPU
seconds). Both exceeded 8 s. The Linux executable was 23,759,344 bytes
against the 19 MB budget. These measurements apply to `f74fefd2`.

### Checkout builds, overlay input and reproducibility

Gdev `a23e70c4` and Wchair `b1cb8dbe` used Squid `0aed3090`, Ink
`24babbb8` and the same plugin for both hosts. Linux CLI `bb3df190`
matched Rust Pen `faf1afc1` on all 437 conformance and 901 determinism
frames per game. The input and render packets, schema, extension
records and final snapshots matched byte for byte. At 960 × 640, four
52-frame project runs with the console open and closed matched Rust's
recordings and traces, including text composition, wheel and drag input.

The table reports median wall time in milliseconds. Alternate the two
Goose builds for six timed `compile --project` runs after warm-up.
For three-frame project runs with the overlay, use four timed passes
through all three builds in alternating order. Both Goose hosts used
`--gpu --aot`. Rust has no standalone compile command.

| Operation | Goose `dd445c5f` | Goose `bb3df190` | Rust `faf1afc1` |
| --- | ---: | ---: | ---: |
| Gdev compile | 804 | 353 | — |
| Wchair compile | 488 | 278 | — |
| Gdev project run | 2,323 | 1,759 | 1,866 |
| Wchair project run | 2,183 | 1,873 | 1,550 |

The Wasm files and their modification times stayed unchanged. On the
same machine the larger compiler pipe reduced Gdev reads from 119 to
15 and Wchair reads from 66 to 12. Separate instrumented Gdev runs
measured 196–200 ms copying 14.6 MB in large Wasm memory moves before
the slice change and 17–19 ms afterwards. Timing varies with load and
the pipe capacity granted by the OS.

With `SOURCE_DATE_EPOCH=1781260700`, `scripts/reproducible.sh` built
Bounce twice with independent caches. All 18 native files, 23 files
with guest AOT and 112 browser files matched in contents, mode and
timestamp. Every directory matched too.

### Command lines and Linux packages

Linux CLI `2ffbc239` and Rust Pen `44d3d72` (binary `faf1afc1`) returned the same exit codes
for 27 command lines and 101 script cases. All 45 accepted scripts
produced byte-identical input packets. The CLI parses the steps before
loading a project and resolves declared events against the selected
game. The CLI and packaged editor produced identical recordings with a
separate asset directory and editable scene. Both changed the selected
scene from 21 to 45, preserved 105 in the player's saved scene and
stored 45 in the quicksave.

The new script buffers initially raised the CLI to 1,026 Wasm data
regions. A guest growing one page at a time could no longer reach
256 MiB. Borrowing command-line values from one argument buffer reduced
the count to 1,014. The guest reached 256 MiB, retained the earlier
pages and observed a refused grow at the limit.

The build machine's C startup objects required x86-64-v4. The v2
package failed before its first guest exchange under QEMU Nehalem.
With Zig 0.17.0, the player and worker replayed on Nehalem (v2) and
Haswell-v4 (v3) with the interpreter's exact PNG. The v3 game reported
incompatible CPU features on Nehalem. A separate six-frame run on the
native v4 host and both emulated CPUs produced the same recording and
PNG. The local extended WebGPU library linked with cargo-zigbuild
requires glibc 2.28 and loaded with Ubuntu 24.04's glibc 2.39.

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

CLI `7d9f8adc` and GPU `c23a1971` prepared commands for the next picture
while the previous submission was in flight. The comparison used CLI
`8bcf8c8f` and GPU `5bc3ef96` from `d008b91`, and Rust Pen `9f1d3066`.
Each ran the same 724-frame script below at 1280×720 with warm caches,
`--headless --overlap`, `PEN_FRAME_TIMES=1` and kernels disabled. Goose
also used `--gpu --aot`. The two passes reversed the run order. Times in
milliseconds exclude the first ten frames.

| Game | Host | Median, forward | Median, reverse | p95, forward | p95, reverse |
| --- | --- | ---: | ---: | ---: | ---: |
| Wchair | Previous | 5.220 | 5.288 | 8.146 | 7.198 |
| Wchair | With command preparation | 3.617 | 4.257 | 5.218 | 6.605 |
| Wchair | Rust | 3.306 | 3.353 | 4.337 | 5.390 |
| Gdev | Previous | 0.653 | 0.707 | 1.534 | 1.626 |
| Gdev | With command preparation | 0.612 | 0.652 | 1.530 | 1.593 |
| Gdev | Rust | 0.468 | 0.480 | 1.020 | 0.884 |

These results vary with other builds. Under heavy load, one Wchair
comparison improved from 12.91 to 10.19 ms and the reverse order rose
from 5.32 to 5.57 ms. Changes on Gdev were small and inconsistent.
All twelve recordings and traces in the table matched. Every Goose run
logged frames and submissions 1 through 724 in order. Comparing the two
Goose builds, three final pictures matched exactly and one Wchair picture
differed at one pixel by at most 6/255. Against Rust, Wchair's mean
absolute RGB difference was 0.365–0.369/255 and Gdev differed in four
channels by 1/255.

An instrumented run of each game deferred 723 replies and read back pixels
at startup and for the final capture. Tests with a failing device distinguish
failure of the previous submission from failure after accepting a packet.
Only accepted preference changes reach disk. A separate 59-tick script
matched serial output through screenshots, rewind, save and load, including
the final 39-frame replay.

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
76543b3a7e1452af7eb5751ddcbd275888708c438dfb4c268cc7e3ff04d96f11  wtime-aot
4ff52dcd77f3ada84ea0775c007c35ade71a086f2b7a39a22e5cb4d7a181181a  wtime-aot.elf
4c600aa79d9bc661e4a37e5bd5af9ce267f12741d37a5dc33bfc2372a822ac2f  pen
8835f1123825d6afc1f3a41003104f0d3d43990cbe4ea988e4b902f8d7bb3328  pen-bin
ce6cb6ee2ae641d33c1c2515606e354644bb118cc6226de2b8cafcb093525d17  session-bin
08f976b16298b7527185b948144e3c273d49c1e4b56f332019ef3bd69a22bb00  session.wasm
d7b4cf445062459e245e61bb7a9c9880928ddd74fe1754059c05879d510d5b9f  guest.mjs
b442e1d82f62906e5305508ce1e4934f7a26c791bf7c23e87cbb09771e4740f9  session-host/memory.js
686c030c9a07e5ecbc83f6a9d12b5d6998759ec72063e23c01adadf875100198  session-host/math.js
febf4073812ee01f7e57ba20efee4753378c967bf9c0300def02424d38638c6b  session-host/float.js
1239d4d885dcad42201a27ed9324f8f0f760b78700d8db9ced39a511cffe7eae  session-host/package.json
cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30  session-host/LICENSE
eadf08568eb304606681ab4fcaf01d87fc0966ee3fab969d5d74eb56a905d30d  pen-socket
566a044ab458998a1c89a0c31e45ffd8d9dade4c25b029b06d56b0ec28da954d  pen-access
8d17d8f38ac5cb00c00f2835c5efc16c1bbae4c18bdba1ecb2c86a2185031048  access.sh
d1cd02f865098680fec2a8c77aa7d6f55b7e6c2945b44d5422e2739c72fb2342  aot.sh
ac7c71caad110f08f9ca04495641b4c6a9a430aeb2f6b8e2621133bd1cb53592  pen-audio
d3d0de852eba8fc9f58e54b8b88bbe6bf0f74c761fbb5766dfe66e75ed1bc0be  player-bin
3e33c08a5d4fe4785560a621c438aa935aea581b54a223c4fb7c5d8797c5ddf4  browser/player.wasm
51876d98a2240e3cacc6e77c67d4191ec912e5578f651e536963c806fd2db38b  browser/player_compact.wasm
25983941f033bb0e02e3ede28643ce7e5d8c07769511b53eeac67e90bc2ecabb  browser/player_2d.wasm
404a73173e9cdd7f8c3fc51b82027044b92ec812ee7705c601f49ce200f36f2f  browser/pen_web.js
7baf35c4165573baf7d797bb4d1e610f75d404e63bb7ae54fffb35c647ebf4b9  browser/pen_web_bg.wasm
9f62ec1ae2915a5e5c9743ca7a917f83fbb755557cb08f8a90e0db1ec2dc5b4f  browser/player.js
6725b579ae4723bf59a9739e9bbed12d90012ce65bcd87d1d4c99738345901c8  browser/loose.js
6ec4f9e50db0c044996367bfc486967d3763225561d89eb760a37fb02fecf75f  browser/webgpu.js
9a4721236ac4c5e45e36bde729549357424147ae2d391e5d32fecdd30fea31b0  browser/kernels.js
580f0a8847b6f4720742c2f33bf05c5c8953222ef787fec8bad539494a991943  browser/engine.js
49d34dfc5ebec5ab6f62166656dc96adb12d9589d7e263a8129c1ad549c00130  browser/device.js
1948336c831a73b6f5bcbbe8f4f4dda8049ceec37f4c75a83e6ace70bbd3fe94  browser/device_worker.js
e47af3d3ef0c5260e090d21d51fbad60ae02efb15dd166027066a46bd3c65fa0  browser/calls.js
b7bc3d294da8efc7e8c47b7030b6f8e6b3e77d5ca5d6e838cbb30c324bd6081a  browser/call_worker.js
f6529d70c868cf49c9f5108da606368327f06ac9b51bd4a0ce515f51016fc395  browser/sound.js
9067a1719d26c29ab296196abf762b386cb410640e0902e29ee1eff4ffccb476  browser/speaker.js
291903f9ca16c83fef5979c60069d0043ce24f926cb7a5ea77a9529b27f51e54  browser/storage.js
a2cbe22c645268508f42ea51b40437f537275a97d9b11ca34da714999f640794  browser/accessibility.js
7eec2f6e7a79612bf9b84479e21e7d9046b2b90857feda0239d5df8929d6473b  browser/index.html
0905c41be69aed4cd498647b60d2c732e6693093a3043585a7586a8804bd601e  pen-window
5cc8ab838489833024466b68ffe5d79f31141b9fcb388880d207f30915b493a2  pen-gpu
171a66d3f0eb1304e85e8d72dcd68c1ad66a5e6a9c0fa547abc7ccbcf95efe20  pen-window-gpu
bbd0a60bcad0df8faa3d63f704004bab1e85235fb9fe1238ac5a93ba2be853ba  libpen-gpu-callbacks.so
39601851f4bd8eff2cd485d7ac77bab15cf5e5eed9cfd69292a60570f4977b91  libwgpu_native.so
80b917f3ff0ee4737a087725bc640cb0286aca3ad6fca067349b284278afb7f9  test-aot
3569a4cbd7ce28d2b388bca85d76d3a5d0bf7b22530d79b46614df6380839358  pen-guest
6daf0e0819f38a95ff2a0dc9656f36e371f8da949bc6c69ac9af6c7b234b5c96  libpen-aot-callback.so
```

# Linux AArch64 candidate

Cross-built on x86-64. The player and packaged devices ran under QEMU user emulation with Debian 12 libraries and Mesa lavapipe.

```text
b036712cdaa04c485fb787c16d072db5893185c480ba05a537ca7e102b5383e7  aarch64/pen-bin
2e6d20be0d175dfdad59727b03463c1e7a963106d9357095bc2d1714d44355e2  aarch64/player-bin
e26ae6894d9a06fc9ae16e9aec5284d0e57140d9fbf11d546549db4837bb6753  aarch64/pen-window
7f01938d88303b1258a9f1819191e177543a380697cdcf96d8ba1324e5b4b2f3  aarch64/pen-access
5f9cc227ab92e21bf283d6a56db0762fa55f5e7612788875282fd69a30b25547  aarch64/pen-audio
10ad6be68e25d5263792bc1d6a175331ef1611d7ba1878b627393061b0bf1a34  aarch64/pen-socket
e3456e4a8809129109366918bd1959d4bddded0b1d35eaca6e1363dba232ca2f  aarch64/pen-guest
602c1aff59682e15beaa4051f32d5c3e9fe7ada353e524db2e9e140172c71636  aarch64/libpen-aot-callback.so
b1df2539b9bb634e130ada1deafca3ca684b8a154faddffaa859a97018d74ace  aarch64/pen-gpu
42f867006b313d06fa068fcaaa1c9b36a4f1f3e0cbc319c3f5179cacd04cdccd  aarch64/pen-window-gpu
76d0bc7db763da00776a170d3724cd5b975524cde30bc6279293724fab2e7f66  aarch64/libpen-gpu-callbacks.so
d82357a1a53c4d9b0eb90d0b3c1cd75526789d841626d67c786f47c3ef3335e1  aarch64/libwgpu_native.so
d1cd02f865098680fec2a8c77aa7d6f55b7e6c2945b44d5422e2739c72fb2342  aarch64/aot.sh
4c600aa79d9bc661e4a37e5bd5af9ce267f12741d37a5dc33bfc2372a822ac2f  aarch64/pen
970f0b9b180cf95099411d99c7ca72781910787aef444805eb7e5ce4d11e94fa  aarch64/play
```

# Windows and macOS players

The cross-builds used `--desktop --gpu --guest-aot --network`. macOS
ARM64 also used `--baseline`. All three used Zig 0.17.0 and the Goose
wtime compiler at `160d9317` with the patches in `platform/`. The
portable compiler reproduced its own ELF with SHA-256
`f24a5a91aed9ff945f6e79d3fb4bdb5468769aa2d2bd7895657b7eebb6f8e339`.

On identical Pen sources at `79b23d4`, changing the Windows release
settings reduced player.exe from 60,268,032 to 14,519,296 bytes (75.9%).
The shipping build uses goosew -O0, local Binaryen 133 passes, scalar
temporaries for large wtime C functions and Zig -Oz. Full optimization
of each translation unit costs build time. The fast `--baseline` build
remains available. The Linux and Windows players at `484f5c2` measured
17,369,260 and 14,518,272 bytes against the 19 MB and 15 MB budgets.
Under Wine, that Windows player on Direct3D 12 with DXC matched Linux
Vulkan's four-frame capture in both headless and SDL modes. The headless
recording also matched byte for byte. Local package checks include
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
0cfe4d6d20101eed6ef6f00fe68d6bf1033ce8f47c584b97dfb0412d815b2e47  windows/player.wasm
030df9d1faf3b5151cbe20772ab4ca9ebe2f6225eec6915f096264e4e94a2074  windows/pen-guest.exe
c554cf39fd0d135eb24865f492f5215bd4f3c99b6f007647e33479b7630b0fa6  windows/pen-socket.exe
56658088a80b64b02c89ef27d53dfbbd86c2a4cf152ba2ba9794712b9f8c22eb  windows/pen-aot-callback.dll
e2a621d6ae1c72d07c29e36d5c391c57118b906a7168843462529e28a9e857a4  windows/player.exe
bd3f2507113be9fef290dede513c81614127df124f61a8fe36d2d6bb07305f70  windows/pen-window.exe
b5f75697d52ce6dab356ee145a7b443c414d1f13a37737619a4a0e6a0fcb7a03  windows/pen-window-gpu.exe
b37740a72a7a9706216df9f0134894bb7a850b356fd149398c67d874cbcfacb4  windows/SDL2.dll
4367662eb280bc7a777e0d81edd8450893e75ffb414bfd6b8443260f41ae2d87  windows/libopusfile-0.dll
61da1bec4f888a20253d42b535f2952c51d8e9fd24efbc687318c2d20d139262  windows/wgpu_native.dll
aea74ce855b64c7f22029c34f45d57c244593be9fd706d700208a56dd90602d8  windows/pen-gpu-callbacks.dll
07561f16017c9de15450520d24c41dd41240077ec3b5fed833880d12b42dd6f0  macos-arm64/player.wasm
177db24bd81fca447cff658ec195ae22d7247ca793c73b8f8be68c4ca1b073ad  macos-arm64/pen-guest
dfbadca385e1f70fb4e30b33935cc08c7e196bba627baf4300fc02499f0c2c17  macos-arm64/pen-socket
3088cd15eaecb9b486fbead57dda0ae75b86c8a62e617108d8cbcaa65ebf0191  macos-arm64/libpen-aot-callback.dylib
edc256145e0810265baf296f78badacf58411d7cf86a00e19746382f0cf24958  macos-arm64/player
29c752065d5b3d12743bcbca45e96318ed4cf38c201e709499f2361e834aa49a  macos-arm64/pen-window
ba6c2476cefcbdda938b7f117595a2edf0634780383572ebae0699e05cd401b7  macos-arm64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-arm64/SDL2
5bce383d136f8b86fe78a1d18307d517fccfcd343ab28c9ce4e1f5733af7e793  macos-arm64/libopusfile.dylib
e72e8f1777dd0315bfee91c6b7e7b105234d5c1cc1621db4cf92ffee2ac2ae32  macos-arm64/libwgpu_native.dylib
0faace2d763ed1eefb18b82474937510640429c6c77f0886c0110039f8fd3adb  macos-arm64/libpen-gpu-callbacks.dylib
07561f16017c9de15450520d24c41dd41240077ec3b5fed833880d12b42dd6f0  macos-x64/player.wasm
72cd625db2f083a2e3970a9cd186576173400282d5b61965f9726ec91b79c08d  macos-x64/pen-guest
e9117c9e2f5af2fee44146150c06b48ca68c096a5d88daaf37f5594d3773ded8  macos-x64/pen-socket
362b105fd8eb725068e7485db337a47c1187194d01e04971c0e99babb53e7671  macos-x64/libpen-aot-callback.dylib
1b41855e94168889d54cd71c00b8d7c4e867c078165e913e028ce99234469e89  macos-x64/player
323cd531a672fbf74cc3b7db648e7f9aeca7024ed27310310d411182a94fd96f  macos-x64/pen-window
1b0ab5a466cd879dd916454cd2539154a229e17427464d723375fc436093bcc0  macos-x64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-x64/SDL2
43a79c9ddbe18f1864e6d3b3bfdd193192992fca528e910c58895c1a9aea798a  macos-x64/libopusfile.dylib
d5175b3c0675e7f66b677a7c28537ff260a698c82fff96179247cd9c9dec6c8d  macos-x64/libwgpu_native.dylib
a3d93c59d4aa36c68e299d4e6e41540b4662dd179f660ff70da0b1c0a4a4141c  macos-x64/libpen-gpu-callbacks.dylib
```
