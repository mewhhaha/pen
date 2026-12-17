# Linux x86-64 candidate

The digests below identify the build with Linux CLI `2822b79a` and
player `4b818619`. Individual measurements name the candidates tested.
Both Linux GPU builds use `--ray-query` with wgpu-native v29.0.1.1
(`6aed50955d934ac36049ba8d002034841633ae02`) plus the ray query, display,
pipeline cache and WGSL patches in `platform/` with wgpu-core 30.0.1. The x86-64 run
used an RTX 4080 SUPER. ARM64 tests use QEMU and Mesa software Vulkan.

The display tests supply synthetic surface capabilities and run real GPU
pipelines for extended sRGB, scRGB and HDR10. They check padded readback
rows, sprites, replay and moving shadows. Gdev and Wchair matched the
184-frame Rust recordings and packet traces in both scRGB and HDR10.
A physical HDR monitor remains unverified.

### Wchair frame time on 17 December

The 1280 × 720 comparison used a headless RTX 4080 SUPER and Wchair
`881cf540`. Rust main `5b4a771` used release CLI `f0a6b901` and the
pinned wtime-aot v0.10.0. The Goose baseline was `240b546` (CLI
`62325d8e`). The updated Linux CLI was `d4dcc6e5`, with device `de731b03`
and worker `ca26d3e1`. Both Goose builds used wtime's `rewrite/goose`
at `160d9317` with Pen's patches. The updated x64 compiler ELF was
`b744619e`. The two GPU helpers matched byte for byte before their
build stamps.

Run with separate data directories, warm AOT caches, `PEN_FRAME_TIMES=1`,
`PEN_STEAM=0`, `PEN_KERNELS=0`, `--headless --overlap --size 1280x720`,
`--record-input` and a final `--screenshot`. Use `run --gpu --aot` on
Goose. The same script drove both hosts.

```
wait=30 move=640,360 down=W wait=60 down=A wait=30 up=A wait=12 up=W glide=800,460,40 wait=547
```

Each run played 724 frames. Frame statistics cover frames 11–723 to
exclude startup and the final readback. The first four interleaved runs
per build gave median frame times of 3.741 ms before, 3.471 ms after
and 3.168 ms on main. Background compilation sometimes saturated the CPU.

We reversed the order of the four builds each round in a second test.
Before the repeat we set a minimum of 40% CPU idle time and a maximum
of 3% Linux CPU pressure (time with at least one task waiting for CPU)
per run. Five of ten rounds met both conditions for every build. The
table shows the median of each statistic from those five matched rounds.
The shadow-only build was `c6390287`.

| 1280 × 720 | Median ms | Mean ms | p95 ms |
| --- | ---: | ---: | ---: |
| Goose before | 3.759 | 4.199 | 6.560 |
| Stable shadow slots only | 3.620 | 3.955 | 5.911 |
| Goose combined | 3.444 | 3.516 | 5.418 |
| Rust main | 3.207 | 3.251 | 4.234 |

The combined build improved the mean in all five rounds. The median
fell 8.4% and p95 fell 17.4%. Median frame time was still 7.4% above
main. Across all ten rounds including busy runs, median frame times
were 4.258, 4.079, 3.509 and 3.242 ms in table order.

The following measurements isolate different costs. Their savings overlap.

- In 946 shadow passes only the instance buffer offsets changed. Sharing
  singleton transforms across views and reserving room per batch cut
  recorded shadow draws from 267,077 to 125,791 out of 872,401. Reuse
  rose from 69.39% to 85.58%. Main excludes instanced casters from its
  bundles, so its reuse percentage has a different denominator.
  Stable slots alone reduced median encode time from 1.013 to 0.809 ms
  and increased batch preparation from 0.690 to 0.775 ms. The frame
  median improved in only two of the five pairs.
- A preload request shared a reply pipe with the previous submission.
  Collecting that submission first let the CPU prepare the picture
  during the wait. In two early comparisons, median frame time on
  frames 11–95 went from 4.23 and 4.36 ms with stable slots alone to
  3.24 and 3.07 ms with deferred preload.
- Aligning large retained tables to 64 rows cut frames rewriting more
  than 450 uniforms from 23 to one. With repeated vertex and index
  bindings also removed, a command trace averaged 476,216 bytes per
  frame across all stages, down from 562,872.
- In three runs with a process CPU clock in the guest worker, keeping
  live operands in registers across scalar floating-point arithmetic
  reduced mean CPU time per step from 1.306 to 1.165 ms (median of run
  means). Startup and checkpoint calls are excluded. Using v0.10.0 in
  the same worker as a control took 0.479 and 0.481 ms. That control
  is separate from the shipped Goose compiler.
- With the fixed-step AOT pipeline, 646 of 713 frames spent less than
  0.05 ms waiting for the guest in the first four runs (median count).
  The previous frame now includes the cost of draining the reply before
  device traffic. At 640 × 360 the two median frame times went from
  3.45 and 3.30 ms without guest overlap to 3.15 and 2.71 ms with it.
  The corresponding 720p runs improved p95 but showed no median gain
  from overlap alone. The encode timer includes waiting for the guest
  and the prior device response in this mode.

Two separate timestamp runs put mean GPU execution at 3.505 and 3.515 ms
before the changes and 3.496 and 3.486 ms afterward. Main took 3.41 and
3.44 ms. GPU time increases around frame 410 in all three builds. Avoid
inferring a GPU speedup from the overall median. Compiling the host
with `-O2` and running `wasm-opt -O2` made the 360p trial slower, so the
host keeps `-O1`.

Wchair and Gdev (`a78e12b1`) matched main's recordings and packet traces
for all 724 frames per game. Across the four initial Wchair runs, the
last RGB picture differed from a baseline Goose picture by at most
two levels per channel, within the variation between baseline runs.
The final Goose and main pictures still differ. The mean absolute
channel difference on the traced runs was 0.328 on Wchair and 0.00012
on Gdev on a 0–255 scale.

### Batch preparation and x64 arithmetic on 17 December

This comparison starts at `0b556ba` (the combined build above). The
renderer-only CLI was `bd15f197`. The updated CLI `ca51db52` and player
`12113693` used the Goose wtime compiler `c78536f2` from the same
`160d9317` sources with the revised scalar patch. GPU device `719873ff`
matched the previous device up to its 64-byte build stamp. The AOT
worker stayed at `ca26d3e1`. The game, main revision, script, display
size and frame window are the same as above.

In an instrumented run, 783 of 852 draws per frame on average had the
same model matrix in the same slot. The renderer reuses cluster inverse
matrices on exact matches. It checks eligibility and sort order before
reusing the culling permutation and reorders main draws in place. It
still computes visibility for each view.

Of 31,371 scalar floating-point additions, subtractions, multiplications
and divisions in Wchair's Wasm, 13,630 were immediately followed by a
NaN check and selection. Those are static counts. The x64 compiler now
keeps arithmetic chains in XMM registers, loads uncached locals directly
and emits a conditional move for that check. The original local remains
available even when the selection replaces a NaN.

| CPU time per frame in ms | Previous | Renderer only | Combined |
| --- | ---: | ---: | ---: |
| Batch preparation, median of four run medians | 1.160 | 1.018 | 0.996 |
| Guest step, median of six run means | 1.237 | — | 0.971 |

These profiling runs on a busy machine used a process CPU clock for the CLI's batch
boundaries and the AOT worker's guest calls. Each series alternated
the order of builds. Every pair improved. Batch CPU time fell 14% and
guest CPU time fell 21%. The v0.10.0 control in the same worker took
0.498 ms. The two processes can run concurrently, so adding their
savings would overstate the frame-time effect.

A repeat under lighter load using the same number of runs put batch
CPU time at 0.717, 0.631 and 0.606 ms respectively. Guest CPU time
fell from 0.745 to 0.580 ms, versus 0.296 ms for v0.10.0.

With ordinary clocks, the first ten 720p rounds missed the earlier
CPU availability thresholds. Median frame times on that busy machine
were 5.406 ms before, 6.183 ms with only the renderer changes, 5.593 ms
combined and 4.713 ms on main. In four saturated 360p rounds the
previous and combined builds took 14.036 and 15.678 ms respectively.

We repeated the comparison once CPU load dropped, reversing build
order on alternate rounds. Five of eight rounds at 720p and all five
at 360p met the 40% idle and 3% pressure criteria for every build. The
table shows the median of each run statistic from those matched rounds.

| Resolution and build | Frame median ms | Mean ms | p95 ms | Batch median ms |
| --- | ---: | ---: | ---: | ---: |
| 720p previous | 3.552 | 3.473 | 4.450 | 0.710 |
| 720p renderer only | 3.418 | 3.472 | 4.544 | 0.622 |
| 720p combined | 3.516 | 3.472 | 4.609 | 0.610 |
| 720p main | 3.109 | 3.277 | 4.925 | 0.085 |
| 360p previous | 2.199 | 2.399 | 3.620 | 0.699 |
| 360p combined | 2.230 | 2.399 | 3.440 | 0.603 |
| 360p main | 2.364 | 2.414 | 2.900 | 0.081 |

Batch preparation was faster, but the combined build's frame median
improved in only two of the five 720p pairs. Mean frame time barely
moved at either size. The 720p median was 13.1% higher than main's.
Goose was already ahead on the 360p median and remained behind on p95.

Two separate 720p GPU timestamp runs averaged 3.476 and 3.501 ms
before, 3.468 and 3.465 ms after, and 3.417 ms on main in both runs.
GPU work alone occupies nearly the entire 720p frame interval. It
overlaps CPU work, which helps explain the small change in throughput.

Wchair and Gdev matched main's recordings and packet traces for all 724
frames each. Wchair's final RGB capture differed from the previous Goose
build by at most two levels per channel. The mean absolute channel
difference against main was 0.326 on Wchair and 0.00012 on Gdev.

A smaller next experiment is to count cluster parameter changes by
view and skip unchanged writes. Its benefit depends on camera motion
and is bounded by the preparation work above. A larger compiler change
would keep more floating-point locals in XMM registers across branches.
It needs liveness analysis at joins and spill handling across calls.
The guest CPU gap to v0.10.0 was 0.284 ms in the repeat. Only the
part on the frame's critical path can reduce elapsed time.

### Camera precision on 17 December

Rust Pen `c9b3b5e5` and Goose `31aa24bc` came from `6041313`.
Both the Goose interpreter and guest AOT worker matched all 130 input
and output packet pairs, schemas and final snapshots on Gdev `a78e12b1`
and Wchair `881cf540`. The rendering comparison used the same bundles,
1280 × 720, a headless RTX 4080 SUPER and `compare_render.py --aot`.
Gdev used `--gdev`. Wchair used the default script.

Gdev's loading screen matched. The first visible scene showed a small
difference across the picture. With the last packet held fixed and
screen-space reflections disabled, turning off ambient occlusion reduced
the number of differing RGB channels from 11,526 to 190. The atmosphere
pass reconstructs nearby points from depth to filter occlusion. Rust
rounds the view-projection product to f32 before inversion. Goose now
shares that rounding step across the passes that invert the product.

Five Rust draws of the last Gdev frame agreed on 921,472 of 921,600
pixels. Comparing the same pixels before and after the change, the
number of differences fell from 10,091 to three. Each remaining difference
was one level. On the full image, including pixels that varied between
Rust runs, the mean absolute channel error against the same Rust capture
fell from 0.004524 to 0.000433 on a 0–255 scale. On Wchair the error
was 0.05173 before and after. Two Rust captures differed by 0.05313.
In both games the two updated Goose captures were identical and the
recordings matched Rust. These are measurements on these scenes and GPU.

The updated Linux CLI `62325d8e`, player `3d1854da` and GPU device
`722d15d6` passed 69 GPU and eight desktop GPU checks. Browser host
`795c098c` passed 85 checks. ARM64 player `b1b99aab` passed six under
QEMU. Windows CLI `10156236` and player `b13c6e60` passed all 12
under Wine, including local packaging and WebGPU replay.

### Native folder exports on 17 December

An unoptimized Windows build under Wine hit the 300-second checkout
test limit during a folder export. A separate timed run of CLI `7b6f0d85`
stopped after 710 seconds with 184 MiB of player `80afc780` staged.
Its process had used 217 seconds of user CPU. The same Goose SHA-256
loop took 1.51 seconds of user CPU for 4 MiB in a standalone unoptimized
wtime C build and 0.05 seconds with optimization.

The native file service now runs the same Goose copy and digest code.
With the same Gather Lab bundle and `build --no-optimize --aot`, the
first Windows trial (`7a49fc49`, player `653b56cd`) finished in
18.96 seconds. CLI `c8562735` and player `bf0236d4` finished in
6.11 seconds, including Wine startup, with 1.94 seconds of user CPU.
Both players were about 190 MiB. System load varied between these
trials. The timed-out run establishes a lower bound on the old cost.
All 12 manifest digests and sizes matched on disk in each new export.
Both players matched the Linux screenshot and recording over four frames
at 160 × 128. The final CLI also passed the checkout test with an
explicit version store. The installed player and the store object both
matched the manifest. An attempt to package a window device as the player
failed and left the previous export runnable. Linux CLI `31aa24bc`
passed the folder and store patch checks, including late checksum
failure, rollback and retry.

### Guest and plugin comparison on 16 December

With Linux CLI `3fdc36d6`, both the interpreter and the compiled guest
worker matched Rust Pen `db6d9c5b` on isolated copies of both games.
Every input and output packet, the schema and the final snapshot matched.

| Game | Guest SHA-256 | Frames per mode |
| --- | --- | ---: |
| Gdev | `a78e12b1913d99ae2d4438c5cd3091169bc85beae8758d678cff60d1aff8796f` | 120 |
| Wchair | `881cf540c1b183a9e6e200c02238b5aab56ba446cfa33051d8b581764cb0ae90` | 10 |

A compiler plugin closed its child's input and sent an empty write.
On the thirteenth repeated run the Linux launcher exited at `head -c 0`
before replying. Launcher `a475cfa9` handled the same case in 120
alternating interpreter and AOT runs. All 177 session and headless checks
passed with WABT 1.0.42. The Nehalem and Haswell tests used a baseline
Ubuntu loader and C library under QEMU. The mapped guest fixture also
passed with WABT 1.0.34.

### Desktop accessibility

Linux CLI `83b41465`, player `0a24371a` and AT-SPI device `8d08c3e1`
passed the private bus test and both desktop suites (20 software and
eight GPU checks). The Windows baseline player `f1c56e7e`, SDL device
`9a8fdf30`, GPU window `8e12207c` and callbacks `1086c00e` passed
11 package checks under Wine. The optimized Windows player `51ad4832`
passed the same checks and measured 14.76 MB against a 15 MB budget.
Both offscreen images matched Linux exactly.

The Linux window now follows desktop accessibility settings. On a
private D-Bus session, the previous packaged window never appeared
without an explicit flag. During a reconnect the initial implementation
reported 60 after the guest had changed the slider to 65. With the new
snapshot on activation the first read returned 65, and setting 72.5
succeeded. The headless and SDL dummy runs both finished at
`18eed9cac73a7a34` on x86-64 (CLI `3fdc36d6`, player `8f5a2824`,
device `59e5a797`) and ARM64 under QEMU (player `ff4adf1d`, device
`8fe9c140`). The x86-64 CLI also passed the window test directly.
All 20 desktop and eight desktop GPU checks passed on x86-64.

The screen reader adapter uses the same Goose tree as the Linux AT-SPI
device. An isolated Windows test under Wine sent `WM_GETOBJECT` to the
SDL window. The device requested a snapshot and received a tree update.
A 90-frame player run with the request preserved a clean recording.
Wine returned zero to the client. This check covers activation and
delivery only. The Windows CI check reads the Volume slider via UI
Automation and asks for a new value. VoiceOver requires a separate
native check.

AccessKit's tree inspector on Linux reported the expected Unicode
slider label, range, scaled bounds, focus and live caption. Twelve
threads delivered 250 distinct callback messages through SDL. The
AOT player protocol check verifies on-demand activation, a slider
change from 50 to 72.5 and exactly one UI action in the recording.
The packaged Linux AT-SPI check on a private bus covers modal scope,
focus, increment and set value.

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
Wine. It is 14,717,440 bytes against the 15 MB budget. Both [Windows WARP runs](https://github.com/mewhhaha/pen/actions/runs/49887044961/job/153737681888)
at `6c541ca` passed the eight wired pipeline tests, including the depth
case. The [second run](https://github.com/mewhhaha/pen/actions/runs/49887033139/job/153737641785)
also passed all enabled checks. Each job reported 650 passed and ten
ignored across 35 binaries and documentation test groups.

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

### Packaged GPU startup

On Linux x86-64 the test alternated the previous player, device and callback
library (`6a7c24fd`, `3bbdd19b`, `bbd0a60b`) with `4b818619`, `d6ea4a51`
and `38387208`. Both used wgpu-native `39601851`, the same compiled
guest and the same game files. The Gdev module was `59ee3e38` and
Wchair was `9e769a8e`. The timing ends at the first complete frame
reported by `PEN_STARTUP=1`. Each pair used a fresh XDG cache for the
first launch and reused it for the second. Both runs were headless at
1920×1280 with audio and kernel workers off. Each cell is the median
of four runs. Concurrent builds kept the machine busy, so use the paired
results for comparison. The earlier measurements at 1280×720 used
different settings.

| Game | Cache | Previous | Parallel | Reduction |
| --- | --- | ---: | ---: | ---: |
| Gdev | cold | 15.252 s | 9.484 s | 38% |
| Gdev | warm | 4.767 s | 2.494 s | 48% |
| Wchair | cold | 31.782 s | 17.076 s | 46% |
| Wchair | warm | 7.043 s | 4.447 s | 37% |

All eight warm launches per game produced identical input recordings.
Gdev captures were pixel identical. Across Wchair captures at most
three pixels differed from the first reference by one level on a
0–255 channel. The opening batch served all three Gdev texture requests
and all 36 Wchair requests. The GPU tests also covered a same-size edit
and a failed pipeline trial followed by a valid submission with zero
and three compiler workers.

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
2822b79a5467347cd74e29830cae471a284ce779258b2de19ecb4ae8d57730f2  pen-bin
4385107e05143657909aeec1ec6779be8cc1091e537ef4f7bc1eee7561ab2712  session-bin
7d87bcfc068f72bb725a58e86e2277e6c03bf98cef148edd7bb790a39486a912  session.wasm
d7b4cf445062459e245e61bb7a9c9880928ddd74fe1754059c05879d510d5b9f  guest.mjs
b442e1d82f62906e5305508ce1e4934f7a26c791bf7c23e87cbb09771e4740f9  session-host/memory.js
686c030c9a07e5ecbc83f6a9d12b5d6998759ec72063e23c01adadf875100198  session-host/math.js
febf4073812ee01f7e57ba20efee4753378c967bf9c0300def02424d38638c6b  session-host/float.js
1239d4d885dcad42201a27ed9324f8f0f760b78700d8db9ced39a511cffe7eae  session-host/package.json
cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30  session-host/LICENSE
a8584e2ec9ce90c5ec3828e40f44738860afded73b79eeb925408bb31513b35d  pen-socket
566a044ab458998a1c89a0c31e45ffd8d9dade4c25b029b06d56b0ec28da954d  pen-access
8d17d8f38ac5cb00c00f2835c5efc16c1bbae4c18bdba1ecb2c86a2185031048  access.sh
d1cd02f865098680fec2a8c77aa7d6f55b7e6c2945b44d5422e2739c72fb2342  aot.sh
ac7c71caad110f08f9ca04495641b4c6a9a430aeb2f6b8e2621133bd1cb53592  pen-audio
4b818619dc1ff89058f5383c9a7e493d7c159446a999a154bc1252acb11e99a6  player-bin
e5d33b147e179af4eef8e77ce8bdcffa2077fc63540f484b22c4e85fcccf45c3  browser/player.wasm
03131ec93c8cb80558b039c142af7d8f0a71ab5d16c88de2ec7030750757dd7c  browser/player_compact.wasm
47691d4ee4b07a011b3d715b47e2181c6624bace6102cb186838ab0dd7de6678  browser/player_2d.wasm
404a73173e9cdd7f8c3fc51b82027044b92ec812ee7705c601f49ce200f36f2f  browser/pen_web.js
a6ab3265a5e99e8791adad055568b11c65ec743055f97b23603fc26532df15e9  browser/pen_web_bg.wasm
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
377d6665493b6f5733ef90a4f4377e30bb7432e5224135ff397a2cd1d6ec2663  pen-gpu
d6ea4a515d15bf0ab196d77479389f2bde9ba334f4f6a3c43811d64f20f5f390  pen-window-gpu
38387208457c72a8f3ddfb4d117cf896a4ec0bec7a90d241707361c670a83314  libpen-gpu-callbacks.so
39601851f4bd8eff2cd485d7ac77bab15cf5e5eed9cfd69292a60570f4977b91  libwgpu_native.so
6604c720f41efb2b35c64320a2aeecba3d21545c1bc5388faebfb9871ef03022  test-aot
3569a4cbd7ce28d2b388bca85d76d3a5d0bf7b22530d79b46614df6380839358  pen-guest
6daf0e0819f38a95ff2a0dc9656f36e371f8da949bc6c69ac9af6c7b234b5c96  libpen-aot-callback.so
```

# Linux AArch64 candidate

Cross-built on x86-64. The player and packaged devices ran under QEMU user emulation with Debian 12 libraries and Mesa lavapipe.

```text
27be713b04d2a199bafd60092b64455f0401a40794af934eb718474e7846b770  aarch64/pen-bin
bbbabd703db59524db9876cf49cc1caf61eeef87664d79214b8b1a18215c843a  aarch64/player-bin
ddcbaf45e0272966adb22ba0e6f7ef54c26a6869bc61d689301968b69cf1e903  aarch64/pen-window
7dca928e9657df058daf645ce76a37d03ae83113a9280c365e8a0b6ab094cc44  aarch64/pen-access
461b64dceb952e0137e14b513da651193bd2d6e7e8291a24f4bb73244716e2ce  aarch64/pen-audio
b155f4d49d7a2dbcdcb784e91d6d9e670f226e328a5f863ec9be6afcd75c73f1  aarch64/pen-socket
41c32c87786e5bd661af0622e28b9255037e07ed2a0c3f8d19100e0bf74d9a7e  aarch64/pen-guest
bc8917f3ca3422addee30eaf8d1774d4af14718021250c3ff224a360cf47b4f9  aarch64/libpen-aot-callback.so
166e16cd3ed164e83c8d21dac94c68da42e58359a7c8049b870689204136f9a2  aarch64/pen-gpu
f9ef996cc2f100dca0dca601e120e2d5b9524282237b2bc60a544e4d4b97ad76  aarch64/pen-window-gpu
3c2429973bc29e807cd53c61089080614cc3565940a7ab01d4723ebe4a8e8a21  aarch64/libpen-gpu-callbacks.so
d82357a1a53c4d9b0eb90d0b3c1cd75526789d841626d67c786f47c3ef3335e1  aarch64/libwgpu_native.so
d1cd02f865098680fec2a8c77aa7d6f55b7e6c2945b44d5422e2739c72fb2342  aarch64/aot.sh
4c600aa79d9bc661e4a37e5bd5af9ce267f12741d37a5dc33bfc2372a822ac2f  aarch64/pen
970f0b9b180cf95099411d99c7ca72781910787aef444805eb7e5ce4d11e94fa  aarch64/play
```

# Windows and macOS

### Checkout CLI

Linux CLI `bb760df0` staged the development tools and players for
Windows x64 (`79d78aeb`), Apple Silicon (`57a10f47`) and Intel Mac
(`119fd072`). The IDs in parentheses are the CLI binaries. Each package
passed staging, manifest, target and patch checks with a saved game.
Under Wine, the Windows CLI compiled a plugin project, kept the last
valid game after a bad edit, ran tests in separate workers and packaged
an AOT game locally. The package matched the Linux input, output, schema,
snapshot, WebGPU image and recording. The native CI jobs run the target
CLIs separately.

With `79d78aeb`, a single test module over 128 KiB took 1.72 s to compile
and run, then 0.27 s to rerun with a filter. A damaged checksum forced
a rebuild. An edit that returned false failed as expected, reverting the
edit restored the passing result, and a multi-module run created no new
cache entries. The same CLI ran `test-squid --jobs 1` on Gdev's
`tests/interface_speech.sq` through the real compiler plugin. The three
tests passed in 692.9 s with an empty module cache and 103.1 s on the
repeat. Filtering to `symbol` passed the selected test in 59.8 s. These
times include source compilation and test execution under Wine.

The Windows CLI `0475f29f` ran under Wine against separate checkouts of
Gdev `a23e70c4`, Wchair `b1cb8dbe`, Ink `24babbb8` and Squid `0aed3090`.
The plugin `2d2fbeb2` was the same `squid.wasm` used for Linux. Only
the granted compiler path in each game manifest changed. The Windows
Squid compiler `9d3bc706` was built with goosew and Zig from the named
revision plus [the path patch](../plugins/squid/compiler-goose-windows.patch).
The unpatched compiler rejected drive paths when reading native assets.

Both devtools modules matched Linux. The game modules differed in bytes,
so each platform ran its own output. The Windows CLI compiled both with
the Goose wtime backend and MinGW GCC. Each run matched all 901 Rust
reference input and output packets, schema, extensions and final snapshot,
first with an empty guest cache and then with a warm one. Gdev took 240.3 s
and 11.9 s. Wchair took 147.1 s and 13.7 s. These times include writing
traces under Wine. They do not measure performance on Windows hardware.
All 82 Wchair guest tests passed with `test-squid --aot --jobs 3`. The
three Gdev cases in `tests/interface_speech.sq` passed with one worker.
The compiler and linker ran before the individual 600 s test deadlines.

In four cold Linux builds per game with each release compiler, both
the original (`8f4057f8`) and patched (`447b166f`) compilers emitted
both variants of the game module. Each run used a fresh plugin cache.
Linux CLI `f43c4ef5` with `--aot` matched all 901 Rust packet pairs,
extensions, schema and final snapshot for both Wchair variants
(`066a6a51`, `959abb2a`) and both Gdev variants (`57e4d5bd`, `2be19c87`).
The compiler output itself varied between runs.

With Windows CLI `f876d8ed` under Wine, `new --plugin squid` found
`squidc-goose.exe` in the sibling checkout, generated the project and
bindings, and returned an error for a missing checkout. The real starter
passed all three tests and `run --project` produced a four-frame capture
with packet hash `d3fd60936edf830f`.

| Module built on Windows | SHA-256 |
| --- | --- |
| Gdev game | `7fc3cf1ea5420e6ba7138af8ba3d4d594ac3e5eb44d9f6abb4d851516acad62c` |
| Gdev devtools | `a78828bde5b0bcb615d86ccf794d34f2494910a38bb8a349e16b6844839be0fb` |
| Wchair game | `e94cbe5d7ae40fb96195110cb6b6fa00d377fde9ac675702281dfa8a6c8135bd` |
| Wchair devtools | `d399eeba19160cf65489a9338f433d3a180f2ba2f4a39bf5e22cf247c14d73ab` |

### Players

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
ddbcdf787ed4e46e34e8fc0bbffaf1eea1a14e91ef2f4ecde591fec068911578  windows/pen.wasm
79d78aeb39f44b8643b136531306093ace5c496d6284ae104be18e60edc0ee4d  windows/pen.exe
dfac424b0e1ffccff3ad78163c05a6495ab45e54dedd6e8d09223541d0740a85  windows/test-aot.exe
519210136207f8ec79746216931b01a9be1ef0fc4200b67c72af55e15454aae7  windows/wtime-emit.exe
d602b0163707d8b1197baaf88afa38812da58cd10e5be6ab31afa2d0915c1a64  windows/player.wasm
a35b843ca45b65334847b3a4be847e5de7448f92f889f4966df8dd50abc2baf6  windows/pen-guest.exe
3372fe7507e7a3b39e0b8079aa68bb89a2c2e04752ceae1278ade187fe3023bb  windows/pen-socket.exe
851aceec8d8b11780f6b8384304a7aac122d9d803b297d9eccec498ac4d73c8a  windows/pen-aot-callback.dll
dc5f8482fe111b2761d08f434d762783bec943bda0bb7fb5987000fa5e1f5139  windows/player.exe
528ab538b11409d949ecd32f8449c0b239e5e58ddd56e976a3f7a7cecd7b682a  windows/pen-window.exe
bae40dc29eb0a450273f017d7c24a5c86d81149a2f1421743758ddfd71d04a8a  windows/pen-window-gpu.exe
b37740a72a7a9706216df9f0134894bb7a850b356fd149398c67d874cbcfacb4  windows/SDL2.dll
4367662eb280bc7a777e0d81edd8450893e75ffb414bfd6b8443260f41ae2d87  windows/libopusfile-0.dll
61da1bec4f888a20253d42b535f2952c51d8e9fd24efbc687318c2d20d139262  windows/wgpu_native.dll
17c315ce85447d3fd432d9bcad9f761577f75f1553239e2db84c525b4a7c7e2a  windows/pen-gpu-callbacks.dll
ddbcdf787ed4e46e34e8fc0bbffaf1eea1a14e91ef2f4ecde591fec068911578  macos-arm64/pen.wasm
57a10f47be7894b51258f71b651f1b1ec3e9a8f9e9ad51c401c78305aa0d6609  macos-arm64/pen
0327d4c7ec397447637dd9eca944788aac9e0193db66e8efd08571237d234209  macos-arm64/test-aot
9d1b60c8ff61bf7d7f2a1fc84da5bcdc19dc4cfe69d9a4e50e015dc58d4ad140  macos-arm64/wtime-emit
57af8833b7d4538d22c72d1a8e5cdcd87dd794740079a3293bdce49f2cdd7ce4  macos-arm64/player.wasm
41293d492dc1ec63fc36d71b3d453e75275e91b6773dbb2110d2fbd2803e6da3  macos-arm64/pen-guest
e17aa8a8e562da9073e7dd2922152cbffc704b064a3a964ec65610d3f73104e5  macos-arm64/pen-socket
4b193d7d37af4c59aa44070540146c69c06623e8d4f0e4c32e3715d1a51187c1  macos-arm64/libpen-aot-callback.dylib
fe0df01dd31e0285b0a46332148b03d1e71fd0e8940abdc4aee3cc0a7421ad7c  macos-arm64/player
b4d3367a9634e97fb3887d1fe638dee06218c19fdebffef4aea42e21a55cd53d  macos-arm64/pen-window
de700edcc3210ca10e897284cf16ec31c8eca7e4925a2c70cdb3cceac3d05ed3  macos-arm64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-arm64/SDL2
5bce383d136f8b86fe78a1d18307d517fccfcd343ab28c9ce4e1f5733af7e793  macos-arm64/libopusfile.dylib
e72e8f1777dd0315bfee91c6b7e7b105234d5c1cc1621db4cf92ffee2ac2ae32  macos-arm64/libwgpu_native.dylib
0faace2d763ed1eefb18b82474937510640429c6c77f0886c0110039f8fd3adb  macos-arm64/libpen-gpu-callbacks.dylib
ddbcdf787ed4e46e34e8fc0bbffaf1eea1a14e91ef2f4ecde591fec068911578  macos-x64/pen.wasm
119fd0724756631301d2ab4fce3803001cd30a4192a7b2efe2784b0ff8b126c5  macos-x64/pen
86ee4376160d0971bd258959d19fcda37b16d6e0ba28aa2b7ecc12fe810b4458  macos-x64/test-aot
123415b58e75fd2625d2431095eec2470a21b0c8ff64a9be5d448d187875aeb3  macos-x64/wtime-emit
57af8833b7d4538d22c72d1a8e5cdcd87dd794740079a3293bdce49f2cdd7ce4  macos-x64/player.wasm
c064e5f4bddd8b977e7d9990d028d1b631d4eb61d43f5c632b3e57e21db72fcb  macos-x64/pen-guest
96c36bf56869437c67ae903cd456c7abbea89e80cc23f9cee03f9b991ca0b66d  macos-x64/pen-socket
19ae8f0e05ec5167b7aa0fad042f113b13ad41f997bc45e7f5b408efbc5c37bd  macos-x64/libpen-aot-callback.dylib
bb114a8292f6203de61c24b73cd212d6f1d4674145f8da440e24c61baeaa2635  macos-x64/player
0bb037ef4f566d7a827a3341f724d7c62e8490e1dceb57a3f21991f1b2ffada1  macos-x64/pen-window
f4fdb2cfc84706f1fda476bd68d98d135a7df55019747f8a3b40e844d4ae23d1  macos-x64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-x64/SDL2
43a79c9ddbe18f1864e6d3b3bfdd193192992fca528e910c58895c1a9aea798a  macos-x64/libopusfile.dylib
d5175b3c0675e7f66b677a7c28537ff260a698c82fff96179247cd9c9dec6c8d  macos-x64/libwgpu_native.dylib
a3d93c59d4aa36c68e299d4e6e41540b4662dd179f660ff70da0b1c0a4a4141c  macos-x64/libpen-gpu-callbacks.dylib
```
