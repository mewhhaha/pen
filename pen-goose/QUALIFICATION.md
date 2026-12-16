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

The 1280×720 input script has 184 frames. These measurements used the
CLI at `0f3f2b2` before the host file path change. With guest AOT and both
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
| Gdev | 0.80 ms | 1.38 ms |
| Wchair | 3.18 ms | 5.71 ms |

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
9a4450fa36972de5bbf02acb750722b562fcb4104f0f1ab123066b6696f3a36c  pen-bin
2b7330f4304732008b533ed49c2cde87bac0a0723f2cd5f976126ff2a49afd5e  session-bin
2a65fc725ae32de6c0174c9b13753f0e961e5f74a040dee278860d215e061c18  session.wasm
2333461a06d614a239a3cc604739d41c0d8dc5eb3a7b215bc10ec6674617242e  pen-socket
0e4cc66c34f0d308a6af847643144fb48f6c4e0064f03c77c84a5d47ba1530fc  pen-access
8d17d8f38ac5cb00c00f2835c5efc16c1bbae4c18bdba1ecb2c86a2185031048  access.sh
81e87a1893556b9c378a8dd97d1a56e62d1e3f12421908b9f2f7fafb549ac12d  aot.sh
cca729772076fc7e9e79f1b8801cb2166ea64c58f02d2d528ec72864e782f602  pen-audio
d77728d260a368bf1eb5074d138a89b4c1c1d93d7cdd614ca8810944298bc9e4  player-bin
9a0b848abfc3c2e009204c4139883da1124e404497d33136163c75054bc07c47  browser/player.wasm
880f7e27f4a685416bfd5e2214728b32d7ec5e600a53426292f50b8c280ce887  browser/player_compact.wasm
011307314590bf895c7605eb047c3409fc757977fe9793b95f6a02be5fe401a0  browser/player_2d.wasm
86dd4f05659c766bf10e207568b149c4e3005b1bd8fcc01684b7e6777ed11d83  browser/webgpu.js
9a4721236ac4c5e45e36bde729549357424147ae2d391e5d32fecdd30fea31b0  browser/kernels.js
4058a0a8af67bb18c63668bf2b1276fafb33040025fc76bb695a38a8a2810334  browser/engine.js
49d34dfc5ebec5ab6f62166656dc96adb12d9589d7e263a8129c1ad549c00130  browser/device.js
9181fa137718bf56c2846be9b97e2b3f7bc6b4e01a2f019db402e568320d1c27  browser/device_worker.js
f3bd04dc9631a4593bb6163f3072b9b07ac8ccd44113a54f0c896f7a45c34beb  browser/calls.js
f8ded1d1db997882b0be314a6f1c7ba08d6cc6d02a1d1b298f1a9ac9d08e2642  browser/call_worker.js
f6529d70c868cf49c9f5108da606368327f06ac9b51bd4a0ce515f51016fc395  browser/sound.js
9067a1719d26c29ab296196abf762b386cb410640e0902e29ee1eff4ffccb476  browser/speaker.js
291903f9ca16c83fef5979c60069d0043ce24f926cb7a5ea77a9529b27f51e54  browser/storage.js
a2cbe22c645268508f42ea51b40437f537275a97d9b11ca34da714999f640794  browser/accessibility.js
6d83767f003ff3d529f3de1853c7c63846b722e8d17d9c5117257515af455e34  browser/index.html
6f20133b27be8f35427e94f9e0fe36c288c621abed6881419088eeada8add3a7  pen-window
76cc5cf738aa1ea3f223a3156fb6b2745de72e53e713d1af14d1dab2bba16a79  pen-gpu
ad7d844d2f6d4296ad5690b0e21f141b4a6b6bd52bc8233e518f6bd9c20664c7  pen-window-gpu
53732de67a8a6411ecc6118671c198e40b6c927b3721e1be6bd251c63ca073e1  libpen-gpu-callbacks.so
93b319701a91f4ba2ebe740faa077aaefc50f82058ed20cce100e27291d51c76  libwgpu_native.so
ccb7097d52254e20dffdba07288a39cb4ebccd11008d46d15f9a80645baac371  test-aot
f73d7798236984453c518d1a016f7df65e8f9006bf95f06ea4b4b9ea52982856  pen-guest
513b43396369b857df1cb5ebda1a722080f1216497e725730aa5c441473d868c  libpen-aot-callback.so
```

# Linux AArch64 candidate

Cross-built on x86-64. The player and packaged devices ran under QEMU user emulation with Debian 12 libraries and Mesa lavapipe.

```text
024439cd0db314ab0fef84d7c5a0028f313c27f7fdc24924739c596411bb0de4  aarch64/pen-bin
03421be4b185bdacac1e0ce0db248e34ef2fbde58d59672cc99c99e86a1af8e7  aarch64/player-bin
9de6953cc283e3a999bf60319b21a179d25ed7fdcc6ca36b11eeef77ed913fb3  aarch64/pen-window
5028e54adef64b6dacc2890e6395be756c20b0e90391a3799a051764b8b20cd2  aarch64/pen-access
fc09c373c952f054cf7e4cd66238a1e33bdc199ee7466301bf0ebce561c5c12d  aarch64/pen-audio
946a2c04e6d260614f7a6747b4037f3e85592bc74cb8957fa6003152c16b900f  aarch64/pen-socket
ef08dedc94ee8054f4dbe5153e1ea17781b78ea94499254812e6933a99cf4de0  aarch64/pen-guest
bfa666506a57003ec7d2fc3aeca58ea0af04d74cb18b61bb7180b1ad7f8115ba  aarch64/libpen-aot-callback.so
9bea35ead5586019202980cd477c225eb6df05858b5d5afd6968e77bd613c509  aarch64/pen-gpu
e9ca7438332c5f76865ef7112cd0effb4ac99b0a26d7435779971c30e20ee115  aarch64/pen-window-gpu
aa7a7ebd56927ef1530e2c62403f5b028755471947e4ebd4814f0444f71423cd  aarch64/libpen-gpu-callbacks.so
982ea51d18c4f564d1a7742037bf8e519c6b94bde1054fdb3696132b05466816  aarch64/libwgpu_native.so
81e87a1893556b9c378a8dd97d1a56e62d1e3f12421908b9f2f7fafb549ac12d  aarch64/aot.sh
9e379e0ecb6fa60c24a6cf84308cffec30996645a22d63f87d1e398fd8ea4d19  aarch64/pen
5cb92e37f37f3ba126f983a99b12f4eab1011d5a9afb42bbf7162f6fe6d35ce3  aarch64/play
```

# Windows and macOS players

These cross-builds used `--desktop --gpu --guest-aot --network --baseline` with
Zig 0.17.0 and the Goose wtime compiler at `4b1487f` with the process and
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
5ad8e5dca7a8b9fc6164ebfa9ce49cb63bc0e0d365c5568717842387a1e518f3  windows/player.wasm
2d82a2b2535f191e0614bd03cc635b3c0cc4f0934e2f62159bbfd4efddb61402  windows/pen-guest.exe
7e345eacdd70cd29ba7125a619d90105c4edd5163602f9a6752df7c8cce06f13  windows/pen-socket.exe
bd7ed7c9904525f682561830c4cf543f5a1a9728afcfb451780302a0e489b8b5  windows/pen-aot-callback.dll
3e89763dc14dbd13a4ae2f9d6f0709ff7a65d71e939ad63dd4886e9e8db19607  windows/player.exe
15828e04939e07e2b224bed7e9efb8e515efe0dcbcb0da3aa092363085f1911b  windows/pen-window.exe
8d86ee8bea7d11a7218ebe04e26ab0a6ccc3b5fbd007e206c528efec56e60a10  windows/pen-window-gpu.exe
b37740a72a7a9706216df9f0134894bb7a850b356fd149398c67d874cbcfacb4  windows/SDL2.dll
4367662eb280bc7a777e0d81edd8450893e75ffb414bfd6b8443260f41ae2d87  windows/libopusfile-0.dll
61da1bec4f888a20253d42b535f2952c51d8e9fd24efbc687318c2d20d139262  windows/wgpu_native.dll
a0b7ef81619a6e516b97808552613caeba944555bc9fb433fbf3492cbe688cbc  windows/pen-gpu-callbacks.dll
5ad8e5dca7a8b9fc6164ebfa9ce49cb63bc0e0d365c5568717842387a1e518f3  macos-arm64/player.wasm
69d1435989ba0b72708dd4295bd9e6a6192c012319c4c4b1ade8f7a578968890  macos-arm64/pen-guest
9f01a49974930fe08d99d029936c51947dc6ef65ba2bd1ff822ae2da8e461738  macos-arm64/pen-socket
8d234d5ac8113b3ddc3e5c3028a5a93b2d7d3c9445b3c463f6d33b2260e460f1  macos-arm64/libpen-aot-callback.dylib
c77eb42a24320bd772b109fadad08e591262fbe8e198cae9b13fb041ba32992c  macos-arm64/player
e90a59285915ce6f1df8a1fe359933a5c84d7956115cb25e13270116be0d3330  macos-arm64/pen-window
09bb016fcd19f0ba16b787b5ef0c1637af5c64310a1b0ea67ee168f174cba854  macos-arm64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-arm64/SDL2
5bce383d136f8b86fe78a1d18307d517fccfcd343ab28c9ce4e1f5733af7e793  macos-arm64/libopusfile.dylib
e72e8f1777dd0315bfee91c6b7e7b105234d5c1cc1621db4cf92ffee2ac2ae32  macos-arm64/libwgpu_native.dylib
0faace2d763ed1eefb18b82474937510640429c6c77f0886c0110039f8fd3adb  macos-arm64/libpen-gpu-callbacks.dylib
5ad8e5dca7a8b9fc6164ebfa9ce49cb63bc0e0d365c5568717842387a1e518f3  macos-x64/player.wasm
a2b3a8e0b7f52e995db9fc0f26e86b30a872f132fdd8cd3fef25256035695465  macos-x64/pen-guest
88b3de24bed362b830b5dbaca66b30372d18aa94ab730b3e4ff5abec561162e4  macos-x64/pen-socket
2e0509c48bab70a17bd14d3749072bb6ce6a764c40cff096efc48701ce47781f  macos-x64/libpen-aot-callback.dylib
9c6cf7f892f5a940bad939d39a0c21f8cdcdfb300a64e90a2a5fc70681e66d20  macos-x64/player
ba35c894cc12ca667fcfe3f205b5ebf6afe8be7b4b6cfff5ef9b4c6adf6d2c78  macos-x64/pen-window
ed5b22affffc3e6d1d5f3bbdf0ed8d957549d9817d8771c176477d78cb7c86ca  macos-x64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-x64/SDL2
43a79c9ddbe18f1864e6d3b3bfdd193192992fca528e910c58895c1a9aea798a  macos-x64/libopusfile.dylib
d5175b3c0675e7f66b677a7c28537ff260a698c82fff96179247cd9c9dec6c8d  macos-x64/libwgpu_native.dylib
a3d93c59d4aa36c68e299d4e6e41540b4662dd179f660ff70da0b1c0a4a4141c  macos-x64/libpen-gpu-callbacks.dylib
```
