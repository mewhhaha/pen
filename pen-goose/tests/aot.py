"""Cross-check compiled gameplay against the same game's interpreter session."""
from pathlib import Path
import platform
import subprocess
import tarfile

from services import make_guest


def check_game_aot(pen, bundle, tmp):
    if not Path(pen).with_name("pen-guest").exists():
        print("[SKIP] Linux guest worker (build with --guest-aot)")
        return
    root = Path(tmp) / "compiled guest"
    root.mkdir()

    def invoke(*args, ok=True, cwd=root):
        result = subprocess.run(args, cwd=cwd, text=True, capture_output=True, timeout=30)
        assert bool(result.returncode == 0) == ok, (args, result.stderr)
        return result

    # These are genuine pen:guest/1 packets including an allocator export
    # whose original name is not wtime:allocate.
    original = (Path(bundle) / "game.wasm").read_bytes()
    for path, opts in [("vm", []), ("aot", ["--aot"])]:
        invoke(pen, "packets", path, "--game", bundle, "--frames", "7",
               "--script", "down=ArrowRight wait=3 up=ArrowRight wait=2", *opts)
    for path in [*sorted((root / "vm").glob("*/*.f32")), root / "vm/native.snapshot", root / "vm/hashes.txt"]:
        assert path.read_bytes() == (root / "aot" / path.relative_to(root / "vm")).read_bytes(), path
    assert (Path(bundle) / "game.wasm").read_bytes() == original

    run = invoke(pen, "run", bundle, "--aot", "--script",
                 "wait=3 save=state wait=2 load=state wait=2 rewind=1 wait=3 shot=over",
                 "--record-input", "live.penrec", "--shots", "shots", "--size", "320x240")
    replay = invoke(pen, "run", bundle, "--replay", "live.penrec", "--size", "320x240", "--shot", "vm.png")
    assert run.stdout.split("fnv1a=")[1].split()[0] in replay.stdout
    assert (root / "shots/over.png").read_bytes() == (root / "vm.png").read_bytes()
    compared = invoke(pen, "diverge", "live.penrec", "--game", bundle, "--aot")
    assert "IDENTICAL" in compared.stdout

    # The Linux archive must run after moving it away from the build tree
    # and must reject a different Wasm paired with a stale native library.
    invoke(pen, "build", "--aot", "--game", bundle, "--out", "game.tar")
    target = root / "extracted"
    with tarfile.open(root / "game.tar") as archive:
        assert "test-compiler" not in archive.getnames()
        archive.extractall(target, filter="data")
    if platform.machine() == "x86_64":
        # Explicit CPU selection implies a compiled guest. The shipping
        # default must match the portable preset even on a newer builder.
        invoke(pen, "build", "--cpu", "x86-64-v2", "--game", bundle, "--out", "portable")
        library = root / "portable/guest.so"
        assert library.read_bytes() == (target / "guest.so").read_bytes()
        bad = invoke(pen, "build", "--cpu", "unknown", "--game", bundle, "--out", "portable", ok=False)
        assert "target-cpu" in bad.stderr and library.read_bytes() == (target / "guest.so").read_bytes(), bad
        invoke(pen, "build", "--cpu", "native\ncopy", "--game", bundle, "--out", "portable", ok=False)
        print("[PASS] portable x64 shipping default, target selection and failed rebuild preservation")
    (target / "live.penrec").write_bytes((root / "live.penrec").read_bytes())
    invoke("env", "WTIME_AOT_BIN=/nonexistent", "./play", "--replay", "live.penrec",
           "--shot", "play.png", "--size", "320x240", cwd=target)
    assert (target / "play.png").read_bytes() == (root / "vm.png").read_bytes()
    with (target / "game/game.wasm").open("ab") as out:
        out.write(b"\x00\x01\x00")
    stale = invoke("./play", "--frames", "1", ok=False, cwd=target)
    assert "does not match game.wasm" in stale.stderr
    print("[PASS] compiled guest packets, snapshot, restore, rewind, diverge and standalone package")

    # The Squid guest exercises externref and re-entrant allocation. Cleanup
    # and allocation traps must be failures and never block the next command.
    squid = root / "checked"
    (squid / "assets").mkdir(parents=True)
    (squid / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    make_guest(squid, [(1, 3, 0, [0] * 4, [])])
    for backend in ("vm", "aot"):
        invoke(pen, "run", squid, "--frames", "3", "--record-input", backend + ".penrec",
               *(["--aot"] if backend == "aot" else []))
    assert (root / "vm.penrec").read_bytes() == (root / "aot.penrec").read_bytes()
    make_guest(squid, [], finish="unreachable")
    bad = invoke(pen, "run", squid, "--frames", "2", "--aot", ok=False)
    assert "squid:finish_invocation" in bad.stderr and "worker failed" in bad.stderr, bad
    make_guest(squid, [])
    module = squid / "game.wasm"
    # Replace the allocator's return value with another signed LEB of the
    # same size. This leaves the custom ABI metadata and all offsets intact.
    body = module.read_bytes()
    alloc = b"\x41\x80\x80\x02\x0b"
    assert body.count(alloc) == 1
    module.write_bytes(body.replace(alloc, b"\x41\x80\x80\x00\x0b"))
    bad = invoke(pen, "run", squid, "--frames", "2", "--aot", ok=False)
    assert "worker failed" in bad.stderr, bad
    print("[PASS] compiled Squid handshake, exact recording, null allocation and cleanup failure")
