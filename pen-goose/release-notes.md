<!-- Pen 0.2.6 -->
**Works with current Squid.** The bindings that Pen generates no longer repeat a name inside a function, which Squid refuses since 0.22.0. Run `pen codegen` after updating. This release is tested with Squid 0.25.0.

**Frames take 10 to 24% less time.** Median guest frame on a 4-core Xeon, Pen 0.2.5 and 0.2.6 in turns:

| | 0.2.5 | 0.2.6 |
| --- | ---: | ---: |
| Gdev, interpreted | 1.29 ms | 0.99 ms |
| Gdev, compiled | 0.079 ms | 0.062 ms |
| Wchair, interpreted | 13.8 ms | 12.4 ms |
| Wchair, compiled | 0.81 ms | 0.67 ms |

**Compiled games for Windows and macOS.** `pen build --aot` turns these games into machine code directly instead of going through C. The Linux archive can now compile them. In 0.2.5 it stopped because a file was missing. You still need Zig, and a Windows or macOS player built from source. `--cpu native` is now refused for these games, so name a level such as `x86-64-v3`.

**Compiler fixes.** Pen is now built with wtime 0.18.53 and goosew 2026.6-25. Before, ARM64 code could lose a value across a call to the host, and goosew could drop a needed bounds check in some loops. No game is known to have been affected.

**Profiles show more.** `PEN_PROFILE_FRAMES=120` also prints the 95th percentile of each phase, and splits GPU time into passes such as shadows, ray tracing and denoising. See the [README](https://github.com/mewhhaha/pen/blob/v0.2.6/pen-goose/README.md).

### Linux tools

The Ubuntu 24.04 x86_64 archive includes the Goose CLI, native player, guest AOT compiler, Squid Wasm plugin and browser hosts. Verify it with `sha256sum -c pen-tools-0.2.6-ubuntu-24.04-x86_64.tar.gz.sha256`, extract it into a fresh directory, and add that directory to `PATH`. Keep the files together. For desktop play install `libsdl2-2.0-0`, `libopusfile0`, `libvulkan1` and a Vulkan driver. Squid projects need a separate Squid compiler.
