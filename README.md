# Pen

<img src="docs/art/squid-pens/loop.svg" width="160" alt="Loop, Pen’s magenta squid fountain pen" />

Pen runs WebAssembly games natively and in the browser. It provides the host,
renderer, audio, services, compiler plugins and development tools. Game logic
lives in applications such as [Gdev](../gdev/README.md); reusable game systems
live in [Ink](../ink/README.md).

The owned-storage integration is **unfinished**. One real Gdev main frame has
passed native Pen with an inspected screenshot. Recheck later compiler/library
changes and continue fixture/browser/recovery qualification. Read
[CONTINUE.md](CONTINUE.md) and [AGENTS.md](AGENTS.md) for exact evidence.

This is a greenfield project. Breaking changes are welcome; remove superseded
implementations and APIs rather than maintaining legacy compatibility.

## Development

The [Goose implementation](pen-goose/README.md) provides the CLI, runtime,
browser host and Squid compiler adapter. The build uses goosew and wtime-aot.
Build the compiler in the sibling Squid checkout to work on Squid projects.

```sh
sh ../squid-lang/compiler-goose/build.sh --release
bash pen-goose/build.sh --desktop --guest-aot --gpu --http
bash pen-goose/build.sh --web
pen-goose/out/pen test-squid --aot --project examples/bounce
```

Use `just test` for the host suite. Its fixtures need Binaryen, WABT and Node.
[Gather](examples/gather/README.md) shows a Goose guest and mod. Run GPU checks
sequentially and headlessly. Inspect the screenshot and trace for real game
checks. See the [tool reference](pen-goose/README.md) for platform dependencies.

Preserve guest ABI **8**, session protocol **2**, copied numeric packets and
explicit checkpoint/restore. A rejected presentation does not automatically roll
simulation back. Language tasks are retired in the new ABI; copied-buffer host
workers and application data queues remain.

## Documentation

- [Book contents](docs/SUMMARY.md) and [first game](docs/first-game.md).
- [Full tools and runtime reference](docs/reference.md), retained from the
  former README. Some examples still require migration verification.
- [Game contract](docs/game-contract.md), [guest ABI](docs/guest-abi-next.md),
  [services and workers](docs/services-as-tasks.md), and
  [packet diagnostics](docs/packet-diagnostics.md).
- [Testing](docs/testing.md), [qualification](docs/qualification.md),
  [shipping](docs/shipping.md), and [browser export](docs/web-export.md).

Use affected tests during integration. Full game-dependent native/browser/GPU
qualification remains pending until the actual game fixture builds. Never infer
current readiness from earlier release measurements.
