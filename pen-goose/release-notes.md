<!-- Pen 0.2.6 -->
**Works with current Squid.** The bindings that Pen generates now follow the stricter rules of Squid 0.22.0. Run `pen codegen` after updating Pen. When you update Squid as well, your own code has to follow those rules too: in a game made by `pen new`, change the line in `src/main.sq` to `io const main = func host => return use run host`. This release is tested with Squid 0.25.0, and a new game also runs with 0.21.0.

**Game code takes 10 to 23% less time per frame.** Medians without rendering, on a 4-core Xeon, Pen 0.2.5 and 0.2.6 in turns:

| | 0.2.5 | 0.2.6 |
| --- | ---: | ---: |
| Gdev, interpreted | 1.29 ms | 0.99 ms |
| Gdev, compiled | 0.079 ms | 0.062 ms |
| Wchair, interpreted | 13.8 ms | 12.4 ms |
| Wchair, compiled | 0.81 ms | 0.67 ms |

**Compiled games for Windows and macOS.** `pen build --aot` turns these games into machine code directly instead of going through C. The Linux archive can now compile them. In 0.2.5 it stopped because a file was missing. You still need Zig, and a Windows or macOS player built from the 0.2.6 source, since older players are refused. For Windows and Intel Mac games, `--cpu` no longer takes `native`, `x86-64` or `core2`. Name a level such as `x86-64-v3`, or leave it out for `x86-64-v2`.

**Compiler fixes.** Pen is now built with wtime 0.18.53 and goosew 2026.6-25. Before, ARM64 code could lose a value across a call to the host, and goosew could drop a needed bounds check in some loops. No game is known to have been affected.

**Profiles show more.** `PEN_PROFILE_FRAMES=120` also prints the 95th percentile of each phase. With `--gpu` it splits GPU time into passes such as shadows, ray tracing and denoising. Headless GPU profiles now wait for the previous picture, so their render times are higher than in 0.2.5 and can't be compared with it. See the [README](https://github.com/mewhhaha/pen/blob/v0.2.6/pen-goose/README.md).

### Linux tools

The Ubuntu 24.04 x86_64 archive includes the Goose CLI, native player, guest AOT compiler, Squid Wasm plugin and browser hosts. Verify it with `sha256sum -c pen-tools-0.2.6-ubuntu-24.04-x86_64.tar.gz.sha256`, extract it into a fresh directory, and add that directory to `PATH`. Keep the files together. For desktop play install `libsdl2-2.0-0`, `libopusfile0`, `libvulkan1` and a Vulkan driver. Squid projects need a separate Squid compiler.
