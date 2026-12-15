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
d566759fa7abb239689f4faba9844fee21d67892071795a502de0c4d1f15b992  pen-bin
8618cbb1bc7f2f29c4b7c4913e9694f2cd6969d55d9c51629a10c80d8e66e576  session-bin
616a5c2ecfc50bd3dfd98e4e52da19d8a2b9e1eb5a3266104b797b4e7ade1b57  session.wasm
1e6aa907fd0e4267bb43ac62e841d834e19b82f05d69f5e4eb685f3beccb753b  pen-socket
0e4cc66c34f0d308a6af847643144fb48f6c4e0064f03c77c84a5d47ba1530fc  pen-access
8d17d8f38ac5cb00c00f2835c5efc16c1bbae4c18bdba1ecb2c86a2185031048  access.sh
81e87a1893556b9c378a8dd97d1a56e62d1e3f12421908b9f2f7fafb549ac12d  aot.sh
cca729772076fc7e9e79f1b8801cb2166ea64c58f02d2d528ec72864e782f602  pen-audio
da29e9e882149e798d94b4bf4d59cfcb144f41b22e446cbc02881f20d7648aba  player-bin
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
5b07c76d216d889a3698242f4a7ae55e9542d1436e24abbd6b5683ecf25cf6b8  aarch64/pen-bin
860e8472dc3313a8fb2dca8b9ecb1bebef42bfc7ba22ae76d33939b7a5253065  aarch64/player-bin
4797db376b9d675dac4f093464d1692c78f88b58426685e9a368ff2afba43570  aarch64/pen-window
622ddc32b39646e23f12cd5072d4705ded93e2bbb2aeeced058dc8a4fd637212  aarch64/pen-access
7633571ffcb0352a68ec2e16568e6684ac1d1703baabec723789474725328c7f  aarch64/pen-audio
d100b2f9cb7ed85122641a2ea4aab6189155968b392d011cbca07ec4c4361d82  aarch64/pen-socket
929996f2b0d47c1f368d6a313769b65832388d4a608553a99ad8189d58fc07c4  aarch64/pen-guest
8d47a7b8bf541a9b74c71d2fb33daad6623b505141c38365e5831dcd06e22c78  aarch64/libpen-aot-callback.so
9f7483db4905b2814234793f5d473cee8a878238a737246bf988ac1f8ef6ef49  aarch64/pen-gpu
64476213ad4f2d6c663c137be664eda857de452c81e8123c5f24ccabcbbb8b3e  aarch64/pen-window-gpu
72d0c55422fce2ded28388385fd2bfa4769aa3d2f0b6ef883bdc90773b9114dc  aarch64/libpen-gpu-callbacks.so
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

The Windows backend commits individual Wasm pages on demand. A 20-frame audio run under Wine committed 577 pages (36.1 MiB)
in a 27.4 GiB linear address range.

```text
90722c2589706c1524b4b3a95c4024a4aec0a9e2b5f05e978dc964047b1214c5  windows/player.wasm
c9a815d04bc4b8d6991c358a548383221fdafeee956c137b6cca457464ad4631  windows/pen-guest.exe
c70982b5596cdd687fd1cc08509b222af1b3707ed16404ec9c696f4875bfc2b5  windows/pen-socket.exe
143d3e373ecadb509078332e7da315048d6b78451be06fc41d3ed6c0cad41cc5  windows/pen-aot-callback.dll
5703fcc172b6a575ed7da704db2e9d1c01a81a69ad12db2e17d424d59655f061  windows/player.exe
f198d543d0bbfdbd1301dfe488d6ccbc16d7a09a6a2326632bf65cd1d7e30854  windows/pen-window.exe
3e3fb1663896fa3f22a99cce836d3975c137758aab6019b675c87341179fe08b  windows/pen-window-gpu.exe
b37740a72a7a9706216df9f0134894bb7a850b356fd149398c67d874cbcfacb4  windows/SDL2.dll
4367662eb280bc7a777e0d81edd8450893e75ffb414bfd6b8443260f41ae2d87  windows/libopusfile-0.dll
61da1bec4f888a20253d42b535f2952c51d8e9fd24efbc687318c2d20d139262  windows/wgpu_native.dll
a7d3f269960a28f1301315f53e98e44fa98ec48b6640e962e518d0c760ca0e5c  windows/pen-gpu-callbacks.dll
90722c2589706c1524b4b3a95c4024a4aec0a9e2b5f05e978dc964047b1214c5  macos-arm64/player.wasm
7ee25a5edc2853b10b4ffb99f97db02c3898b41c393cde05a9bd272c0a647bdb  macos-arm64/pen-guest
08e26a69e8ca8640600fa5aebbe1bdf4281b6b40da45b0ae16f003283392e99f  macos-arm64/pen-socket
d1667d97bda43b939b52510979151686def1d7d1125dcb0b3a12158c837817b7  macos-arm64/libpen-aot-callback.dylib
8ff36385ab6badcb995e03cd7fe585b970a06cdc2a7cb9722a12155cc0360651  macos-arm64/player
275cf96c10f5cad6aaa50ecb31cef842bda9dac9b4ca36729c96fa6d41fad496  macos-arm64/pen-window
9edeb9ea2fb4eb115b3206f1796dbdb35ce06a3bb1c39b56a9bbf99aa3ce61d2  macos-arm64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-arm64/SDL2
5bce383d136f8b86fe78a1d18307d517fccfcd343ab28c9ce4e1f5733af7e793  macos-arm64/libopusfile.dylib
e72e8f1777dd0315bfee91c6b7e7b105234d5c1cc1621db4cf92ffee2ac2ae32  macos-arm64/libwgpu_native.dylib
0faace2d763ed1eefb18b82474937510640429c6c77f0886c0110039f8fd3adb  macos-arm64/libpen-gpu-callbacks.dylib
90722c2589706c1524b4b3a95c4024a4aec0a9e2b5f05e978dc964047b1214c5  macos-x64/player.wasm
4fde8685548942a47e13f5d834229bae3c943596b1173b8917da37c5d33f5fc9  macos-x64/pen-guest
e83fbdec1bfed995b47f542af2db007c242e2c0ff6299068c5c211495bb539a7  macos-x64/pen-socket
840e9e2e63d86dac514395b214dc7f9569427791977ca5d72aa039d189bbe2c2  macos-x64/libpen-aot-callback.dylib
d1be38a08fd30fedc84ff7467b82f45f5430a9c9573d24cb572150f50b64dbca  macos-x64/player
6528942642d47a2bb750bce1e1b29b722c619787a5dbe5bc599d4ec67061218a  macos-x64/pen-window
cffa9d27d44e8273bbeaa0becc41747e66322f18c6551e6156fb59371bb98627  macos-x64/pen-window-gpu
bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91  macos-x64/SDL2
43a79c9ddbe18f1864e6d3b3bfdd193192992fca528e910c58895c1a9aea798a  macos-x64/libopusfile.dylib
d5175b3c0675e7f66b677a7c28537ff260a698c82fff96179247cd9c9dec6c8d  macos-x64/libwgpu_native.dylib
a3d93c59d4aa36c68e299d4e6e41540b4662dd179f660ff70da0b1c0a4a4141c  macos-x64/libpen-gpu-callbacks.dylib
```
