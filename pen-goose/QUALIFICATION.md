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

```text
39c25b844fbaf7cb5b2f4fb1f21976c5e3d62607d8822f8770e318c8f99ba127  wtime-aot
04aa83f7d92b9cce3851831a4ff6192e99d9d6704670d1a3ec82d52825a44959  wtime-aot.elf
9e379e0ecb6fa60c24a6cf84308cffec30996645a22d63f87d1e398fd8ea4d19  pen
a0bc840b796af479414a25327516c6fc8d07dcbe2ec363be65f7e507c99a2492  pen-bin
8618cbb1bc7f2f29c4b7c4913e9694f2cd6969d55d9c51629a10c80d8e66e576  session-bin
616a5c2ecfc50bd3dfd98e4e52da19d8a2b9e1eb5a3266104b797b4e7ade1b57  session.wasm
1e6aa907fd0e4267bb43ac62e841d834e19b82f05d69f5e4eb685f3beccb753b  pen-socket
0e4cc66c34f0d308a6af847643144fb48f6c4e0064f03c77c84a5d47ba1530fc  pen-access
8d17d8f38ac5cb00c00f2835c5efc16c1bbae4c18bdba1ecb2c86a2185031048  access.sh
81e87a1893556b9c378a8dd97d1a56e62d1e3f12421908b9f2f7fafb549ac12d  aot.sh
cca729772076fc7e9e79f1b8801cb2166ea64c58f02d2d528ec72864e782f602  pen-audio
fee9744de80b845dd965577e70bb74d99f64862a366148fcc072968140a77299  player-bin
a215666d3cd490a620ea0e1aa225d998c0e446ce0386d9ff9462d61dba96522f  browser/player.wasm
9dd6fb95212dfe42712bdca0f37caa11506b6cd772805ff33f9404e8d91050bf  browser/player_compact.wasm
6339825eb17e056d5e27369de3cc96a464a433eb4ee1014dfc2eea1fe93095c7  browser/player_2d.wasm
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
b768d337eb01044f219d7b3830b0a323ad4b2a4852bb455ebcfcab24693fa5b5  pen-window
4a857b0f4c03cc4c2ae40ddb421bc864684acbebced6d374c7a44d3c7c20c1c0  pen-gpu
331351241458f360e3f14e9a3a8c991269a7d936a8758ad9042afea74454ab36  pen-window-gpu
53732de67a8a6411ecc6118671c198e40b6c927b3721e1be6bd251c63ca073e1  libpen-gpu-callbacks.so
93b319701a91f4ba2ebe740faa077aaefc50f82058ed20cce100e27291d51c76  libwgpu_native.so
220889444f6f68d13ea41070303adcf2dd7dd487c7b4105747f2bc673b067252  test-aot
961ea25acd7962e35ddc2c8632b9fce4d402c77d6bef332fdc9ecba7024bbca4  pen-guest
513b43396369b857df1cb5ebda1a722080f1216497e725730aa5c441473d868c  libpen-aot-callback.so
```

# Linux AArch64 candidate

Cross-built on x86-64. The player and packaged devices ran under QEMU user emulation with Debian 12 libraries and Mesa lavapipe.

```text
1fa051f62cbe167b497b027aa8de0fa793d57c7f7e2cee29b1a264a8db8efaf8  aarch64/pen-bin
68be2b6d0194ec3fe0d17d235f98b7cc3e530de13ed3aa7629e7d31b56594dcb  aarch64/player-bin
55174c1865bfea97bf9818b3371a2ce13b20fa6ead0efe0da34bf26f15a4b303  aarch64/pen-window
7a68a38096b6722e097fd0f2ae50655b8dfc2bf330952d179fb59433a72a202e  aarch64/pen-access
0491797bd7351d12b10e342e388e7c7285042bfc32322394b1b5d7a1092e254d  aarch64/pen-audio
1c16020bbdfe75312ea2c73a8b87776571841d1ac32898324d27330a782754c3  aarch64/pen-socket
34f455058c7f4d757667bb78c45748ed343f412a1387f1b40a49fcc16359c35f  aarch64/pen-guest
b1efe8fe7ddc82148ecb4ca61f40f5ddf5bedb1fac8fda49f4219f69920b4092  aarch64/libpen-aot-callback.so
5e57bd2634a147642dc74a6e6da83a4a05c94fdadcfe6243238d40e0f13a159f  aarch64/pen-gpu
ba8dc36cdc401caf9412d32149effe1c46f9c0114db61b76efc88a0aee505cd2  aarch64/pen-window-gpu
79840630a3932de51ee55b0e1f1db07e0c22bbffe7231071474da1577f2b2e74  aarch64/libpen-gpu-callbacks.so
982ea51d18c4f564d1a7742037bf8e519c6b94bde1054fdb3696132b05466816  aarch64/libwgpu_native.so
81e87a1893556b9c378a8dd97d1a56e62d1e3f12421908b9f2f7fafb549ac12d  aarch64/aot.sh
9e379e0ecb6fa60c24a6cf84308cffec30996645a22d63f87d1e398fd8ea4d19  aarch64/pen
5cb92e37f37f3ba126f983a99b12f4eab1011d5a9afb42bbf7162f6fe6d35ce3  aarch64/play
```

# Windows and macOS players

These cross-builds used `--desktop --gpu --guest-aot --network --baseline` with
Zig 0.17.0 and the Goose wtime compiler at `69b1328` with the process and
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

Windows and Linux packaged players agreed on 90 scripted frames via
both direct UDP and a TCP relay. Two late viewers joined a Windows
broadcast from frames 30 and 330 and matched frame 390. A separate
360-frame run under Wine matched the two UDP recordings and the final
packet hash after WebSocket playback. All traffic used loopback.

Windows under Wine recorded a 29.97 fps MP4 with stereo AAC, a muted
WebM replay and a Matroska movie with a decoded Opus voice. Decoding the
files with FFmpeg checked the video frames, padding and channel levels.
A failed replacement kept the previous movie and removed staging files.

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
c4412cf46ead1a0b1438ceea6f1e9984b7a45a9a0fd74abf486eb0f16e7ecb06  windows/player.wasm
7cfdf7c6cd5492fd6266c1d00348e63d1ed123d21f3f544d163638e447f69ed0  windows/pen-guest.exe
2ab571d486ef56f60d600b72b643c387e5c9cda69b32446fff1283b3e3cbdedd  windows/pen-socket.exe
0a3f31a9e9eaf8331cdcae000567c5a2859949d1abd8be5307f6b9ee3c93a6b1  windows/pen-aot-callback.dll
fbeef64882b5c2575c763a0461adaada8799ecdcc2cb763c8b238ae542a41f51  windows/player.exe
80882dd699e021ed16e6d15e87fc8fd6f1efa80aee70ecf1c6dd2e107447e0af  windows/pen-window.exe
32438f81507c9f858db34fd7e4e46a30ec54db752f32dffadc62eb42f4d0360c  windows/pen-window-gpu.exe
b37740a72a7a9706216df9f0134894bb7a850b356fd149398c67d874cbcfacb4  windows/SDL2.dll
4367662eb280bc7a777e0d81edd8450893e75ffb414bfd6b8443260f41ae2d87  windows/libopusfile-0.dll
61da1bec4f888a20253d42b535f2952c51d8e9fd24efbc687318c2d20d139262  windows/wgpu_native.dll
bf137a42dfb36e0fac01ec3fad342c926dc98757d41b8a33a9063101f8d24edf  windows/pen-gpu-callbacks.dll
c4412cf46ead1a0b1438ceea6f1e9984b7a45a9a0fd74abf486eb0f16e7ecb06  macos-arm64/player.wasm
897ea3dfa87d7f3292ea3288bba943791835fe4b6cd5eedaa8bbc6b4aa4ebd6d  macos-arm64/pen-guest
e5b9f382c6be4f639da21a13416b47bbe36306ba315bb892fb43d9290e795f7f  macos-arm64/pen-socket
9365d64fafd94bd18748256b8b69df0d4d9055f7ff39cea02486a4ae92ea8566  macos-arm64/libpen-aot-callback.dylib
0138c5981d2ce16b20ef8c39c8148ca939df3822ef3aaa33870ad83ac95d57b8  macos-arm64/player
904d6e4099799e06f95200927873cf5da5e1d90dc5b468b361c5ae3febf75510  macos-arm64/pen-window
e353f2deeb22d3f3bb1bc52703430a849ebae6ef3e1b70aed16ec0fd0cc7f83c  macos-arm64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-arm64/SDL2
5bce383d136f8b86fe78a1d18307d517fccfcd343ab28c9ce4e1f5733af7e793  macos-arm64/libopusfile.dylib
e72e8f1777dd0315bfee91c6b7e7b105234d5c1cc1621db4cf92ffee2ac2ae32  macos-arm64/libwgpu_native.dylib
0faace2d763ed1eefb18b82474937510640429c6c77f0886c0110039f8fd3adb  macos-arm64/libpen-gpu-callbacks.dylib
c4412cf46ead1a0b1438ceea6f1e9984b7a45a9a0fd74abf486eb0f16e7ecb06  macos-x64/player.wasm
7338da4090edf3e84a3afa55e6e52af6753aae460ee94d6001b54131af807e03  macos-x64/pen-guest
1c80e2fbb85c319882847620b597c48cae8fb65b5d77948b8ecdd599287b8326  macos-x64/pen-socket
852dbd01a445b8187f3a23d82f7a8950de0fce9c6cd0863ee9e06238c78b62ee  macos-x64/libpen-aot-callback.dylib
ec5055cbbd61bfaa39526e2b40fe5c734afc72121c047938fc56d56b6b030e80  macos-x64/player
66dc7b468e15b986f696ad2d78c6d68928e215b292ffb4a14469940836410daf  macos-x64/pen-window
634823f15d0ae2013d492ba40909ad4fad478b2ca70ca7dd31ea44a61a17fd77  macos-x64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-x64/SDL2
43a79c9ddbe18f1864e6d3b3bfdd193192992fca528e910c58895c1a9aea798a  macos-x64/libopusfile.dylib
d5175b3c0675e7f66b677a7c28537ff260a698c82fff96179247cd9c9dec6c8d  macos-x64/libwgpu_native.dylib
a3d93c59d4aa36c68e299d4e6e41540b4662dd179f660ff70da0b1c0a4a4141c  macos-x64/libpen-gpu-callbacks.dylib
```
