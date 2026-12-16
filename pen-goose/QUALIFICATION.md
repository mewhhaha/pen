# Linux x86-64 candidate

These SHA-256 digests identify the tested executables for the current checkpoint.
Both Linux GPU builds use `--ray-query` with wgpu-native v29.0.1.1
(`6aed50955d934ac36049ba8d002034841633ae02`) plus `platform/wgpu-ray-query.patch`
and `platform/wgpu-display.patch` with wgpu-core 30.0.1. The x86-64 run
used an RTX 4080 SUPER. ARM64 tests use QEMU and Mesa software Vulkan.

The display tests supply synthetic surface capabilities and run real GPU
pipelines for extended sRGB, scRGB and HDR10. They check padded readback
rows, sprites, replay and moving shadows. Gdev and Wchair matched the
184-frame Rust recordings and packet traces in both scRGB and HDR10.
A physical HDR monitor remains unverified.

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
64a5a6148efa1e44600b105d88de65be3b2d8225817806baae7bde71d60334be  wtime-aot.elf
9e379e0ecb6fa60c24a6cf84308cffec30996645a22d63f87d1e398fd8ea4d19  pen
2a098d31209bd8e0c9a9989e0af2982640d63bf605edbfe2aa4ed27ce13f4eed  pen-bin
2b7330f4304732008b533ed49c2cde87bac0a0723f2cd5f976126ff2a49afd5e  session-bin
2a65fc725ae32de6c0174c9b13753f0e961e5f74a040dee278860d215e061c18  session.wasm
2333461a06d614a239a3cc604739d41c0d8dc5eb3a7b215bc10ec6674617242e  pen-socket
0e4cc66c34f0d308a6af847643144fb48f6c4e0064f03c77c84a5d47ba1530fc  pen-access
8d17d8f38ac5cb00c00f2835c5efc16c1bbae4c18bdba1ecb2c86a2185031048  access.sh
81e87a1893556b9c378a8dd97d1a56e62d1e3f12421908b9f2f7fafb549ac12d  aot.sh
cca729772076fc7e9e79f1b8801cb2166ea64c58f02d2d528ec72864e782f602  pen-audio
238626f030dc6ff1daf7d8e19dd56485fdadb7f78d9f694e82f31b162b378651  player-bin
b3ea8e6b648e2c0d2539ce20578a79445e7659d3c16bbd4bfd8ba591fd27e481  browser/player.wasm
c82da9eb9a58d28c8f034f9f80777cdc9fa901eab7f6bc214ce36cc827c379d3  browser/player_compact.wasm
1007b1f75195179b7836631a9485da84723d1e0752fdf888917411e4f7d96040  browser/player_2d.wasm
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
f573d5316c58238bbbd0ea461dc9c43e544e187bcfbb16d0ce696af37b108990  pen-gpu
9a80c685def39139f1cac3b9baa87d908eedebb701b36248360de11081fa9cd6  pen-window-gpu
53732de67a8a6411ecc6118671c198e40b6c927b3721e1be6bd251c63ca073e1  libpen-gpu-callbacks.so
93b319701a91f4ba2ebe740faa077aaefc50f82058ed20cce100e27291d51c76  libwgpu_native.so
ccb7097d52254e20dffdba07288a39cb4ebccd11008d46d15f9a80645baac371  test-aot
f73d7798236984453c518d1a016f7df65e8f9006bf95f06ea4b4b9ea52982856  pen-guest
513b43396369b857df1cb5ebda1a722080f1216497e725730aa5c441473d868c  libpen-aot-callback.so
```

# Linux AArch64 candidate

Cross-built on x86-64. The player and packaged devices ran under QEMU user emulation with Debian 12 libraries and Mesa lavapipe.

```text
aee9666d4f188be3fea04828bdbc225ed6919c0b2c5a304fa92954812f5933d7  aarch64/pen-bin
2a29323b4885fda6b47afe0d39a50d95f5f3905520d1587ae9c81fe15f8c7fc0  aarch64/player-bin
022a49767103e7d7afe6b39d44a696b83c478255387a916294dfee2994694787  aarch64/pen-window
03b9b3bd8082cd7017642dabd3ce5e563ab5261c28f52d8d44d5da554a25fc47  aarch64/pen-access
0f2bdd2cc6be13aa25f9dd7248de028085655d9b7fc29841ddfdd263f4b9c202  aarch64/pen-audio
2f6c2f2bf0fa479fa9ce404dddca05b11b53379a7a4af42d964ece867f4841d9  aarch64/pen-socket
4374132b346e3d7b24d1a1a83315cec2cc49c7099cfe562236d7abe97ede8727  aarch64/pen-guest
7018d646b4a12dff1ec05e91221c39af365c90b2283d4c0838d97461fb9a30e9  aarch64/libpen-aot-callback.so
df0f9629184fd392a6be033a4aa4fca428e025958f9d7531fc4ed7b9aa403e53  aarch64/pen-gpu
f8686c2b69d7cadad97234a09f15cddbc175809ee8dc029c6316abefa1167b04  aarch64/pen-window-gpu
0ccf852821b5fa8240f9be8bdf06b946126625c7b486eee6fdf9d880aea86dc6  aarch64/libpen-gpu-callbacks.so
982ea51d18c4f564d1a7742037bf8e519c6b94bde1054fdb3696132b05466816  aarch64/libwgpu_native.so
81e87a1893556b9c378a8dd97d1a56e62d1e3f12421908b9f2f7fafb549ac12d  aarch64/aot.sh
9e379e0ecb6fa60c24a6cf84308cffec30996645a22d63f87d1e398fd8ea4d19  aarch64/pen
5cb92e37f37f3ba126f983a99b12f4eab1011d5a9afb42bbf7162f6fe6d35ce3  aarch64/play
```

# Windows and macOS players

These cross-builds used `--desktop --gpu --guest-aot --network`. Windows
and macOS ARM64 also used `--baseline`. Intel macOS used the optimized
build. All three used Zig 0.17.0 and the Goose wtime compiler at `4b1487f` with the process and
guest patches in `platform/`. The portable compiler ELF SHA-256 is
`5b136dfd50ee45444cb9787f5db3c4940a8676f5beec54a0527606886ebb7821`.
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
8f52e85c8bb0ce29fde1c35914765ce7fe9a2f45c080dfb7b48a7218a4be295a  windows/player.wasm
b286dcbf6aa27ea89ea38b20dad5f327874964c7820d314036248565156316d3  windows/pen-guest.exe
551356c0fd93cd2af012d6c6c8f6ee34df930f8ad7c7900f3d65043198a31b73  windows/pen-socket.exe
28803bb87758ebe7fd0666e5631e79f0757b57248e003c737705772b04a481ac  windows/pen-aot-callback.dll
81cb74106c1061bafd6041450c3320573874dac1ef9bf576fe5cf932d82d2041  windows/player.exe
0b15cb31030febb30b0ada66b087cca034ba3e04f4b992e63a81b2dcd6811443  windows/pen-window.exe
9d582ecba1af978d1a94a69305c43a81b85b35983a4f0a471e6019c521ef9054  windows/pen-window-gpu.exe
b37740a72a7a9706216df9f0134894bb7a850b356fd149398c67d874cbcfacb4  windows/SDL2.dll
4367662eb280bc7a777e0d81edd8450893e75ffb414bfd6b8443260f41ae2d87  windows/libopusfile-0.dll
61da1bec4f888a20253d42b535f2952c51d8e9fd24efbc687318c2d20d139262  windows/wgpu_native.dll
fee9cd0f6c4281220de5738c917cfc83ad7fb4637e277449820741bd8c886fcf  windows/pen-gpu-callbacks.dll
8f52e85c8bb0ce29fde1c35914765ce7fe9a2f45c080dfb7b48a7218a4be295a  macos-arm64/player.wasm
3466bc89bc08acf1a7ce09736077f8c8d130bcbf9bda17b8aec7a09019655ad4  macos-arm64/pen-guest
cdeb5e8b07228de109bef2d8c260271b681725e009e8413cbf85c5d9d424e54e  macos-arm64/pen-socket
04f7b846e4fd6ed7b0742f4b91a933afe94cac36273d4883c28b6fa9d9cb037e  macos-arm64/libpen-aot-callback.dylib
2d928027739fdb195ae1fa5d0c615471cc3c15e92c577259fcda02736dd3c917  macos-arm64/player
fbd487543ed664ef3ea91f20bc7bae4d15ba0b7b220d4b2effd0534a02973c97  macos-arm64/pen-window
a7d5b8f83ec0d0b5699234113208f787d0177c0ca7b4d8162f4d16b27df2e3d4  macos-arm64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-arm64/SDL2
5bce383d136f8b86fe78a1d18307d517fccfcd343ab28c9ce4e1f5733af7e793  macos-arm64/libopusfile.dylib
e72e8f1777dd0315bfee91c6b7e7b105234d5c1cc1621db4cf92ffee2ac2ae32  macos-arm64/libwgpu_native.dylib
0faace2d763ed1eefb18b82474937510640429c6c77f0886c0110039f8fd3adb  macos-arm64/libpen-gpu-callbacks.dylib
8f52e85c8bb0ce29fde1c35914765ce7fe9a2f45c080dfb7b48a7218a4be295a  macos-x64/player.wasm
6f0ee88843347abc2b44690f4784415dc515c456c3834c00991bbceb25261ad2  macos-x64/pen-guest
3126f4f1cda520c734538b7a4fc2eae6621e17e0801ad9327b65c906e9ea8203  macos-x64/pen-socket
41a7febcc09a1635e79bb907a17195be0f1aa73e60426145952f6858c9c259f4  macos-x64/libpen-aot-callback.dylib
34b34b5deff55f0ecacce6ea3d5f1bde9494149ae1565bfd2154298a8b26b0af  macos-x64/player
5ca219768f64f3ffbcce29e18792c5715d90fd336a7095cb896d19a52b7570f6  macos-x64/pen-window
13f5b9313d7564b7c683279fd4e98bbea808c46de56b9ccdd1692ce8c80e8da6  macos-x64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-x64/SDL2
43a79c9ddbe18f1864e6d3b3bfdd193192992fca528e910c58895c1a9aea798a  macos-x64/libopusfile.dylib
d5175b3c0675e7f66b677a7c28537ff260a698c82fff96179247cd9c9dec6c8d  macos-x64/libwgpu_native.dylib
a3d93c59d4aa36c68e299d4e6e41540b4662dd179f660ff70da0b1c0a4a4141c  macos-x64/libpen-gpu-callbacks.dylib
```
