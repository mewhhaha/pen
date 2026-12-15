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
4ec6b3f0b70064e50619fd0d7d5829e8daff80c8eada25df6024ca833a83ef0d  pen-bin
8618cbb1bc7f2f29c4b7c4913e9694f2cd6969d55d9c51629a10c80d8e66e576  session-bin
616a5c2ecfc50bd3dfd98e4e52da19d8a2b9e1eb5a3266104b797b4e7ade1b57  session.wasm
1e6aa907fd0e4267bb43ac62e841d834e19b82f05d69f5e4eb685f3beccb753b  pen-socket
0e4cc66c34f0d308a6af847643144fb48f6c4e0064f03c77c84a5d47ba1530fc  pen-access
8d17d8f38ac5cb00c00f2835c5efc16c1bbae4c18bdba1ecb2c86a2185031048  access.sh
81e87a1893556b9c378a8dd97d1a56e62d1e3f12421908b9f2f7fafb549ac12d  aot.sh
cca729772076fc7e9e79f1b8801cb2166ea64c58f02d2d528ec72864e782f602  pen-audio
9a6b94a4831e126794b6ef26a3b0f6da6e98afa1cb61eaa6f83dc93abb819c23  player-bin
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
0724a1fb23b993c4ae2a9859f2b8bf9253128b700ca8477cc8e5b0e12c91ac4a  aarch64/pen-bin
7380659055de8bfca1bbe7ddf40e523c2ca59505765ca9c76bf42ba99b0ca140  aarch64/player-bin
1b07175faa127f2a3f1e2c99f2547fabf4e416e8d96c67af2536aec5a11a7a58  aarch64/pen-window
e16e934da9f40e2f6ffb70c9be2d07b09f8e6df921d9eb24ec8a60e14c7d22bd  aarch64/pen-access
2206fb137c59026f8f2dd70ac63896ef59226b1b699be6dbc3b4f60fa19d5ce7  aarch64/pen-audio
f56143f9519d194bfbb035570de9be8ad9d4b78468d03887a575a36465a77941  aarch64/pen-socket
f307566cdeca2803f90ce5409a7ae0305566fb8ba49a1d14b0d1f172d06ec7ad  aarch64/pen-guest
3f41f847c84dcd8ec7826eeffb4b5a3ef89ae1a65cd9e6dd9a5e0afdd1d4bccf  aarch64/libpen-aot-callback.so
785c77aadb09ccc96c1fd3af8b97309e7a678d85798812ee0e5d5a39795d32b4  aarch64/pen-gpu
2e7dceaf5bc03b67f36feee650a9857e930c0be00e041f004d8fa002f8305f02  aarch64/pen-window-gpu
a78b94f6c3b6f4eeb74e9fe734344a2658a998ef839ceeaf80f5d02f4aa4132b  aarch64/libpen-gpu-callbacks.so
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
400d1a2bbbe88f95ef3ef07d8308d0e763b2d04851b9c98c83c278772b9f4b6c  windows/pen-guest.exe
376ce4a68f38b51d277e89ebb82e16a477ce8227609b85df4091ff446ac48260  windows/pen-socket.exe
ebccbaa84da268358afbb899bd16ac44fe5b23689c341569b0f340ed92cd5e19  windows/pen-aot-callback.dll
1f0f098e4139495d58af50a241e02ccc3c73de662888160ee60d9eb375cadb7d  windows/player.exe
57b20ee23518700f3269a0a275ad7e3b46d04d4168da538b652f6b5ef48c99d6  windows/pen-window.exe
6f2eb4b450cba5657ad42092370054b85be5ac4fb0ff223bc91af2908a3378d1  windows/pen-window-gpu.exe
b37740a72a7a9706216df9f0134894bb7a850b356fd149398c67d874cbcfacb4  windows/SDL2.dll
4367662eb280bc7a777e0d81edd8450893e75ffb414bfd6b8443260f41ae2d87  windows/libopusfile-0.dll
61da1bec4f888a20253d42b535f2952c51d8e9fd24efbc687318c2d20d139262  windows/wgpu_native.dll
9e9fb06c01b5c2c71cab8f13d1d3f50a300fcef18401bf836812548b311bf9ad  windows/pen-gpu-callbacks.dll
c4412cf46ead1a0b1438ceea6f1e9984b7a45a9a0fd74abf486eb0f16e7ecb06  macos-arm64/player.wasm
31fd00b248bd1bb465f9d22114536ecf61b34cebd2a135d9dd4b47cb5bd10a57  macos-arm64/pen-guest
6a34c171e928f70b1ae60ed91467d25a37293f9148fcb0d76013a743507278da  macos-arm64/pen-socket
b8a962fccd977d3456c7307cb05dc97b9a585778a8f5e4ff67f97dbbb652a98d  macos-arm64/libpen-aot-callback.dylib
ec3b4ff29ab5efe199713bea6e3aef83426360665543c6bc86f304445041c23d  macos-arm64/player
04a394c8fa37cef754cdae87b67a26b807f1a15046a1790ab2e0f6340b7ec290  macos-arm64/pen-window
bde2cb707b0af7c267c344325c29ec48e6b042ef06bb1816d4ae89898903bf81  macos-arm64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-arm64/SDL2
5bce383d136f8b86fe78a1d18307d517fccfcd343ab28c9ce4e1f5733af7e793  macos-arm64/libopusfile.dylib
e72e8f1777dd0315bfee91c6b7e7b105234d5c1cc1621db4cf92ffee2ac2ae32  macos-arm64/libwgpu_native.dylib
0faace2d763ed1eefb18b82474937510640429c6c77f0886c0110039f8fd3adb  macos-arm64/libpen-gpu-callbacks.dylib
c4412cf46ead1a0b1438ceea6f1e9984b7a45a9a0fd74abf486eb0f16e7ecb06  macos-x64/player.wasm
a09f241f07c66a4cc1a01385ed8139d9285b608bdb93394624d65c53dbee5b95  macos-x64/pen-guest
95ba429cf26eff8989fcefabc0d2e95d4e8609a66adad40aa6d6cbcdc5a632dc  macos-x64/pen-socket
aac60ad85764d5b884e9813aaeb35748f0aa72a21881483338aec3aa98e9191f  macos-x64/libpen-aot-callback.dylib
de8b09ca012038236fabf83c24a69d533476e79071c857ccb0c7e8d54c3e5dcc  macos-x64/player
f1b4f67c4e858e040ed9db2e0747985120eb9f30526abd13d6717f33fb1a3e7e  macos-x64/pen-window
ae2f64407a0b70d9c548f31f73a6f9cc7ec167679bc0a737da12669d249afb0f  macos-x64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-x64/SDL2
43a79c9ddbe18f1864e6d3b3bfdd193192992fca528e910c58895c1a9aea798a  macos-x64/libopusfile.dylib
d5175b3c0675e7f66b677a7c28537ff260a698c82fff96179247cd9c9dec6c8d  macos-x64/libwgpu_native.dylib
a3d93c59d4aa36c68e299d4e6e41540b4662dd179f660ff70da0b1c0a4a4141c  macos-x64/libpen-gpu-callbacks.dylib
```
