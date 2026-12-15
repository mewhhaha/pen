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
5bd805a8b5a91c9e0f29b82dd6c18fa87a10310d46d9789d495c65e93b469592  pen-bin
8618cbb1bc7f2f29c4b7c4913e9694f2cd6969d55d9c51629a10c80d8e66e576  session-bin
616a5c2ecfc50bd3dfd98e4e52da19d8a2b9e1eb5a3266104b797b4e7ade1b57  session.wasm
1e6aa907fd0e4267bb43ac62e841d834e19b82f05d69f5e4eb685f3beccb753b  pen-socket
0e4cc66c34f0d308a6af847643144fb48f6c4e0064f03c77c84a5d47ba1530fc  pen-access
8d17d8f38ac5cb00c00f2835c5efc16c1bbae4c18bdba1ecb2c86a2185031048  access.sh
81e87a1893556b9c378a8dd97d1a56e62d1e3f12421908b9f2f7fafb549ac12d  aot.sh
cca729772076fc7e9e79f1b8801cb2166ea64c58f02d2d528ec72864e782f602  pen-audio
d40fd83cf1e28444772cbb1e8c636829af9c0db2854f49277c32b01362fe299a  player-bin
c4b0ecc3c95910dec4ed2cb55491561ed8e28a3c91ef54956e63b2de9911aee5  browser/player.wasm
5bdfabe3ad9061799cc187fac53f85afe0cc1bd9b63f7c6eb4ee47db0e8b8937  browser/player_compact.wasm
2f87bf21ba99f1398b763cb95db2872d0f1ee8f76bebff3f19141881791d8bb6  browser/player_2d.wasm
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
57c894ea10130b1d351338231f94b2b2ab2d2f640bee0171663718cc5eaf4fad  aarch64/pen-bin
d08eff3e980d46bec7475b81132440a9a80a410044fd7814dd1a184cb7d6613d  aarch64/player-bin
874cd282afaa35a6598fa641724ef485c9a879185e2d313fbbb6d18ac8fb5da0  aarch64/pen-window
6ea33ae3afc75a124121dcee2db958cbdc28330813182e654ea3c2e4c84f03f4  aarch64/pen-access
0c937326efd1a1561122ed307c99a4c6fc8af9524413b6098a62b4cfd58b2c3e  aarch64/pen-audio
ea038590555bb469e032e3a08f38a932e4b1fbdfcbf2fcc6259ea70e8389492f  aarch64/pen-socket
b777714a93505cff5cbeede26061ceb23750e02cb651c44157e692629f1b5c1d  aarch64/pen-guest
871fd26f9641566b667b329cd4032e165026d651d6cfa407ee96912f585c2354  aarch64/libpen-aot-callback.so
bb37c8566a2e17012c98c0c9e37364a635314e8ed8a9360d0d869c3cb8640683  aarch64/pen-gpu
f8e0d0ed4a9f4727611cb3f49e4d69b1b5a9b502b5e1e1d9a7d810c70c831343  aarch64/pen-window-gpu
4a6d62af5ed3e07801d930c76f900ac94ddacc3bd1710c11635d0e8f78e036d8  aarch64/libpen-gpu-callbacks.so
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

The Windows backend commits individual Wasm pages on demand. A 20-frame audio run under Wine committed 577 pages (36.1 MiB)
in a 27.4 GiB linear address range.

```text
7909bf368bbfe2e503e3f3e3236f7f23ec49f3279c2cae0624d935225b2e9278  windows/player.wasm
bb5c67ec14f5fa9c856aa4677514c7c8a1f0d9c35c14e0b24ea7d51ed327f6dd  windows/pen-guest.exe
c8fb7cbb1e6b89ac3185082173f0baeb3e3fb3e7087c8130b77d1a5e2971dc9f  windows/pen-socket.exe
9f7ba0d59271e5378b64caf4110643bc00b59e699435553bc1a3c6414727d414  windows/pen-aot-callback.dll
e75c99ceaf49cbf7b50d297a380a615e1b5fa294a442f99aae5ecbf1f81e8d64  windows/player.exe
9abd61ef000b431d0db06bbaf48ba41a6ec5765888bf6d7e2df124af9bb3f418  windows/pen-window.exe
984a2728ea333dbc0ee769932c21fbfa631a30aaec83926982531cb5a32582f3  windows/pen-window-gpu.exe
b37740a72a7a9706216df9f0134894bb7a850b356fd149398c67d874cbcfacb4  windows/SDL2.dll
4367662eb280bc7a777e0d81edd8450893e75ffb414bfd6b8443260f41ae2d87  windows/libopusfile-0.dll
61da1bec4f888a20253d42b535f2952c51d8e9fd24efbc687318c2d20d139262  windows/wgpu_native.dll
735dd93adb6d7145d5ac08e9bd201cec0cf0de1fda1dc23163a4f1380fad8beb  windows/pen-gpu-callbacks.dll
7909bf368bbfe2e503e3f3e3236f7f23ec49f3279c2cae0624d935225b2e9278  macos-arm64/player.wasm
cabfed3f4818feebc573cbe9a3d733859ca004dc8a754d0485adb24739ac0800  macos-arm64/pen-guest
f5419f001f245914d866e6a8f93fcc2fdadf15e1df331de5eb1233d5ebe60cab  macos-arm64/pen-socket
1aab72bb798235857f66587ae8999b7a0a73b0c360bfa680039d4dbc6b86d2f8  macos-arm64/libpen-aot-callback.dylib
c54ccad373d626e586370514c60b7fe9049593345b907a144b9cc7b84acb4b7f  macos-arm64/player
d1859df55060c1eab4feddde845940ef8cdd21c3aa889b58dd5e986401e9aa9c  macos-arm64/pen-window
d76ebf942f12196ac46b415fd2b4a2c7d9957d99a7ae6a252dd09384bae6e56c  macos-arm64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-arm64/SDL2
5bce383d136f8b86fe78a1d18307d517fccfcd343ab28c9ce4e1f5733af7e793  macos-arm64/libopusfile.dylib
e72e8f1777dd0315bfee91c6b7e7b105234d5c1cc1621db4cf92ffee2ac2ae32  macos-arm64/libwgpu_native.dylib
0faace2d763ed1eefb18b82474937510640429c6c77f0886c0110039f8fd3adb  macos-arm64/libpen-gpu-callbacks.dylib
7909bf368bbfe2e503e3f3e3236f7f23ec49f3279c2cae0624d935225b2e9278  macos-x64/player.wasm
3303a10a527680d7943ee57649687eaa2ecb625b087d99a10b96a06f2c23796c  macos-x64/pen-guest
c222e6730ee90cc6a64558368a2f89150697e5cc674414a11d1bf2f1bb522386  macos-x64/pen-socket
c555a9ac755791a49098fb25464daa718e718735b29dadd065b432bba530f6a5  macos-x64/libpen-aot-callback.dylib
8a0f1e7dcc4c69e6fed3744d0bb049fc53b3cf156deea46ba38c9fce0ce7a0b7  macos-x64/player
6155e1ce308d35ddd696913f0ff892d166da8dfd1cd6f972c071c62028234b1a  macos-x64/pen-window
2b04a6d9f7d1deb101418e7b16857c90cdf4bbe227820ab55426d6d0b5386462  macos-x64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-x64/SDL2
43a79c9ddbe18f1864e6d3b3bfdd193192992fca528e910c58895c1a9aea798a  macos-x64/libopusfile.dylib
d5175b3c0675e7f66b677a7c28537ff260a698c82fff96179247cd9c9dec6c8d  macos-x64/libwgpu_native.dylib
a3d93c59d4aa36c68e299d4e6e41540b4662dd179f660ff70da0b1c0a4a4141c  macos-x64/libpen-gpu-callbacks.dylib
```
