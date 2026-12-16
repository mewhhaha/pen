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
ce7bb003e98cf4a89866d272b1ab4d852cf2ac713b22b9169690c01f75874793  wtime-aot.elf
661799ce1236a07ab5ed0309156f0cec2d2e98b38811255e23309c2e9fd00d87  pen
007987d056985f424e243a76bd31f43ebb56703216ca972cfad4908df4282c79  pen-bin
e563ab2a8bfaaa7e1bd8c390bf748fea05899fe600ac794552d4ed0e3b8787a8  session-bin
b32fbba4e4baf4ed6673b664629a0eae8645819e2101c1a7302662f91dd2e616  session.wasm
80f87d89d31aa65a9e0c9003504bdaa32f3f7e41489fad89b00c6d383dafd370  pen-socket
0e4cc66c34f0d308a6af847643144fb48f6c4e0064f03c77c84a5d47ba1530fc  pen-access
8d17d8f38ac5cb00c00f2835c5efc16c1bbae4c18bdba1ecb2c86a2185031048  access.sh
81e87a1893556b9c378a8dd97d1a56e62d1e3f12421908b9f2f7fafb549ac12d  aot.sh
cca729772076fc7e9e79f1b8801cb2166ea64c58f02d2d528ec72864e782f602  pen-audio
f9c4de3f2075863b75e8a2e2b83ca22ea25743bc882c4e5d1629b3d982bd15b9  player-bin
a0dc6595b800874f260a8f9fea2490d9ec2a311f3f5f271db343985b7df314fd  browser/player.wasm
d1b3c0f2d071590f33fcb12d5e95ce3e12ab9c7ff6b52cd1da3fd72b897019ed  browser/player_compact.wasm
e79337f4e7b3d87601bc97802a07ce020f04216f05b2e702c925d71b0c4908bb  browser/player_2d.wasm
86dd4f05659c766bf10e207568b149c4e3005b1bd8fcc01684b7e6777ed11d83  browser/webgpu.js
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
6d83767f003ff3d529f3de1853c7c63846b722e8d17d9c5117257515af455e34  browser/index.html
6f20133b27be8f35427e94f9e0fe36c288c621abed6881419088eeada8add3a7  pen-window
e968b34884f001588e0e9aeee21cdb7bf7b7e7dc7a0b416f53e9680ccbc13792  pen-gpu
dd7e712cffb48baf8276709e74fa005d1613af8e642094dfa89ce0d949052a97  pen-window-gpu
53732de67a8a6411ecc6118671c198e40b6c927b3721e1be6bd251c63ca073e1  libpen-gpu-callbacks.so
2a7ecf10f64d95bc4be62f3da9efdb872b3a68db4fb255ba9d9c7f8d2b8ec7e7  libwgpu_native.so
331228e3ad5c39c4aaa6e54d3fdb1019e2d3f019b880f4bc0f61e82caffbaf18  test-aot
f73d7798236984453c518d1a016f7df65e8f9006bf95f06ea4b4b9ea52982856  pen-guest
513b43396369b857df1cb5ebda1a722080f1216497e725730aa5c441473d868c  libpen-aot-callback.so
```

# Linux AArch64 candidate

Cross-built on x86-64. The player and packaged devices ran under QEMU user emulation with Debian 12 libraries and Mesa lavapipe.

```text
a60baa8a1ef533416b3e9d2c8cec041c3313e7ee0f6f7f26efd50b9659c6fb17  aarch64/pen-bin
ca2391ab9979a8cee665f169a6682a6182ed88e394544cd02a8308e18e31ddfa  aarch64/player-bin
5827a7f6d623e6a59c51214358cf4e322bc3be90465640e4ed343036ba6159f8  aarch64/pen-window
929123f475c1f90a4d5daf5163e066b5f79cb0df0eaf956ddc33cbffc087c739  aarch64/pen-access
47b3e5e0028642196f0bd5a845079da9b319ccb991973f7d72a2b404ce1d5f64  aarch64/pen-audio
392d5da0b846cc30ed7401f58baab1b3ff239897b7dacd69141a65f043ac1c13  aarch64/pen-socket
a7ecc370c1ed95c35ac497b812c2ec715f0d49df7076020c83d1565bee6686ca  aarch64/pen-guest
6d381aa2a0fdede9b5ddeb89ab3290d726c2bb548fdd234e074c6039074a02c8  aarch64/libpen-aot-callback.so
6e2251b6a94eb5717936f79ee7ed9fe6f58996563db29fe1d25fd7506709717b  aarch64/pen-gpu
c3f585270363a5f082e83e01a435bb49280336d59fb246743ffed7649d8e2c82  aarch64/pen-window-gpu
6e880869bb1bcf7b9f8bb699e1a7a7ff39f45343246e4df007f2463f81f9e6be  aarch64/libpen-gpu-callbacks.so
d82357a1a53c4d9b0eb90d0b3c1cd75526789d841626d67c786f47c3ef3335e1  aarch64/libwgpu_native.so
81e87a1893556b9c378a8dd97d1a56e62d1e3f12421908b9f2f7fafb549ac12d  aarch64/aot.sh
661799ce1236a07ab5ed0309156f0cec2d2e98b38811255e23309c2e9fd00d87  aarch64/pen
381529b9fad0bb091ac76150cc9fdd4d6e0ccacfdb6663599b05198de1445b6d  aarch64/play
```

# Windows and macOS players

These cross-builds used `--desktop --gpu --guest-aot --network`. Windows
and macOS ARM64 also used `--baseline`. Intel macOS used the optimized
build. All three used Zig 0.17.0 and the Goose wtime compiler at `7dd38f4` with the SIMD, process and
guest patches in `platform/`. The portable compiler ELF SHA-256 is
`2b64d2d2658e83930c5e9cc34b93935dffbfe0ca2b837684715843e1e162c69e`.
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
12a5ca9ec2888967ce8363396ec10f8ef68102df673339bede82dcb6482638e0  windows/player.wasm
2a8d659706a41a58bb25f4378dc7a4ae16ef52f234fc07b0cb326c6e39f9343b  windows/pen-guest.exe
8a682ae6cbfc981accc1e30dfeef2fea1c82323ce9c1c30fcf8f0cf14a835b20  windows/pen-socket.exe
7592186ebf6ae947f43ba8ce00047e17c2c34d9196ca53b55b97d7fdb19cb1e8  windows/pen-aot-callback.dll
0c4714ed8d56bdcba870db449a46b8b3c7dd89aca9ec2245a4fa6bbb49af8c25  windows/player.exe
089d645fec89f4c9cfd82ad8d6069c844afdfeb1a2a756fe186dbd41b91bcdf0  windows/pen-window.exe
2ce69f733386743ec83493a6f03669d431e4a9bfc37de2b2049bfc1bf470058b  windows/pen-window-gpu.exe
b37740a72a7a9706216df9f0134894bb7a850b356fd149398c67d874cbcfacb4  windows/SDL2.dll
4367662eb280bc7a777e0d81edd8450893e75ffb414bfd6b8443260f41ae2d87  windows/libopusfile-0.dll
61da1bec4f888a20253d42b535f2952c51d8e9fd24efbc687318c2d20d139262  windows/wgpu_native.dll
59c3802bdd5cda681893970dff2a46248347e5db9d3031fe6fa06aa1d38129d3  windows/pen-gpu-callbacks.dll
12a5ca9ec2888967ce8363396ec10f8ef68102df673339bede82dcb6482638e0  macos-arm64/player.wasm
35d6f8efcd7485428b9b533420709fe877088fb388dd43c2a73ba542cf838294  macos-arm64/pen-guest
7ea3ead57a21d36f59140456fff87dba85abbfec5f51c68ba4be48612f127cc2  macos-arm64/pen-socket
75b26b589c3266b9d0704ae8ba58df36bdfa6d41cd4a18a9485ee813ec2bce5f  macos-arm64/libpen-aot-callback.dylib
4b6bdcf57eb250f6151ac61214e3a2b3341967a31f07e625316a8e9914152588  macos-arm64/player
ff6784dceb5d4724778748aa85abe3a6dafeeb33bfba2c9ee8750a96b616eb12  macos-arm64/pen-window
9a5d4c9a9157a64da7c8d515979b4359c958144fe8e5bb2b2e20a9ae7ea27851  macos-arm64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-arm64/SDL2
5bce383d136f8b86fe78a1d18307d517fccfcd343ab28c9ce4e1f5733af7e793  macos-arm64/libopusfile.dylib
e72e8f1777dd0315bfee91c6b7e7b105234d5c1cc1621db4cf92ffee2ac2ae32  macos-arm64/libwgpu_native.dylib
0faace2d763ed1eefb18b82474937510640429c6c77f0886c0110039f8fd3adb  macos-arm64/libpen-gpu-callbacks.dylib
12a5ca9ec2888967ce8363396ec10f8ef68102df673339bede82dcb6482638e0  macos-x64/player.wasm
f07d9ae986173584a3dbe520102ed2dfdd59faab3b48a59476dae9dd42b638fe  macos-x64/pen-guest
6460c94d035482304696adf5018642410f0b708d250e17845e59c7e2d2e3df32  macos-x64/pen-socket
fb1fee49687b450cdfb890ab7e851f2dd94a87be235345bf82a762686bf57f3d  macos-x64/libpen-aot-callback.dylib
9ade890d9a2ee276a84000f68203252040d7b256f3c26f1797ede2bbc666fff9  macos-x64/player
1c2e69fb3e2032c5664b154a63a811393525f8d7ca2c2051d37bedf5dd362182  macos-x64/pen-window
211e447eb8c9b7ea8b1007d4079086411c852d8106f7f7d6a616be213aef80b7  macos-x64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-x64/SDL2
43a79c9ddbe18f1864e6d3b3bfdd193192992fca528e910c58895c1a9aea798a  macos-x64/libopusfile.dylib
d5175b3c0675e7f66b677a7c28537ff260a698c82fff96179247cd9c9dec6c8d  macos-x64/libwgpu_native.dylib
a3d93c59d4aa36c68e299d4e6e41540b4662dd179f660ff70da0b1c0a4a4141c  macos-x64/libpen-gpu-callbacks.dylib
```
