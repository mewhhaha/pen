"""Cross-check compiled gameplay against the same game's interpreter session."""
import os
from pathlib import Path
import platform
import shlex
import shutil
import struct
import subprocess
import tarfile

from services import make_guest, packet, recorded_events
from remote_tools import counter_module


def check_plain_abi(pen, tmp):
    """Match the Rust host's hook precedence for language-neutral guests and mods."""
    root = Path(tmp) / "plain ABI"
    (root / "assets").mkdir(parents=True)
    (root / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    game = root / "game.wasm"

    def compile_wat(wat, path=game):
        subprocess.run(["wat2wasm", "-", "-o", path], input=wat, text=True, check=True)

    def invoke(*args, ok=True):
        r = subprocess.run([pen, *args], cwd=root, text=True, capture_output=True, timeout=30)
        assert (r.returncode == 0) == ok, (args, r.stderr)
        return r

    base = counter_module()
    compile_wat(base)
    invoke("packets", "baseline", "--game", ".", "--frames", "3")
    modes = [()]
    if Path(pen).with_name("pen-guest").exists():
        modes.append(("--aot",))
    # The second import actually makes the exchange. A private engine
    # allocator alias must never call the unrelated, trapping export.
    duplicate = '(import "pen:guest/1" "exchange" (func (param i32) (result i32)))'
    repeated = base.replace("(module", "(module " + duplicate)
    alias = repeated.replace('"pen:allocate"', '"squid:allocate"').replace('"memory"', '"squid:memory"')
    trap = '(func (export "wtime:allocate") (param i32) (result i32) unreachable)'
    reset = '(func (export "squid:reset") (param i32) (result i32) i32.const 0)'
    both = base[:-1] + trap.replace("wtime:allocate", "squid:allocate") + ")"
    # Local coalescing can turn a temporary copy into a self-assignment.
    # Check the value after a branch and calls that clobber SIMD registers.
    def simd_copy(op):
        return counter_module(f"""
          (func $idle)
          (func $check (local $v v128)
            v128.const i32x4 77 19 42 13 local.set $v
            local.get $v local.{op} $v {"drop" if op == "tee" else ""}
            block i32.const 1 br_if 0 unreachable end
            call $idle call $idle call $idle
            local.get $v i32x4.extract_lane 0 i32.const 77 i32.ne if unreachable end)
        """, "call $check")

    # Each recursive call keeps a 64-slot frame. The final local.get
    # fills the interpreter stack exactly, forcing growth before the next
    # instruction. Check the returned lanes and the live locals on unwind.
    vector_stack = counter_module(f"""
      (func $leaf (result v128) (local $v v128) (local {"v128 " * 28} i32)
        local.get $v v128.any_true if unreachable end
        i32.const 23 i32x4.splat)
      (func $walk (param $n i32) (result v128)
        (local $v v128) (local i32 {"v128 " * 30})
        local.get $n i32x4.splat local.set $v
        local.get $n if (result v128)
          local.get $n i32.const 1 i32.sub call $walk
        else
          call $leaf
        end
        local.get $v i32x4.add)
    """, f"""
      i32.const 1022 call $walk i32x4.extract_lane 3
      i32.const {23 + sum(range(1023))} i32.ne if unreachable end
    """)

    cases = [alias[:-1] + trap + reset + ")", both, simd_copy("set"), simd_copy("tee"), vector_stack]
    for idx, wat in enumerate(cases):
        compile_wat(wat)
        original = game.read_bytes()
        for mode in modes:
            dest = root / f"trace-{idx}-{len(mode)}"
            invoke("packets", dest, "--game", ".", "--frames", "3", *mode)
            for path in (root / "baseline").rglob("*"):
                if path.is_file():
                    assert path.read_bytes() == (dest / path.relative_to(root / "baseline")).read_bytes(), path
            assert game.read_bytes() == original
    for wat in [
        base[:-1] + '(func (export "pen:reset")))',
        base.replace('(export "pen:main")', '(export "pen:main") (param i32)'),
        repeated.replace('"exchange"', '"other"', 1),
    ]:
        compile_wat(wat)
        for mode in modes:
            assert "invalid_abi" in invoke("run", ".", "--frames", "1", *mode, ok=False).stderr

    compile_wat(base)
    mod = f"""(module
        (memory (export "squid:memory") 1)
        (data (i32.const 16) "{packet([1, 1, 9, 111, 0, 0, 0])}")
        (global $ready (mut i32) (i32.const 0))
        (func (export "squid:reset") (param i32) (result i32)
          i32.const 1 global.set $ready i32.const 0)
        (func (export "pen:allocate") (param i32) (result i32)
          global.get $ready i32.eqz if unreachable end
          i32.const 0 global.set $ready i32.const 1024)
        (func (export "frame") (param i32) (result i32) i32.const 16))"""
    compile_wat(mod, root / "mod.wasm")
    run_mod = ("run", ".", "--frames", "2", "--mod", "mod.wasm")
    invoke(*run_mod, "--record-input", "mod.rec")
    frames = list(recorded_events(root / "mod.rec"))
    assert len(frames) == 2 and all(events[-1][:2] == (9, 111) for events in frames), frames
    for wat in [mod.replace("pen:allocate", "squid:allocate"),
                mod.replace('"squid:reset") (param i32)', '"squid:reset")')]:
        compile_wat(wat, root / "mod.wasm")
        assert "cannot load mod" in invoke(*run_mod, ok=False).stderr
    print("[PASS] guest exchange aliases, hook signatures, SIMD local copies and mod reset")


def check_simd_widths(compiler, root, padding):
    """The x64 compiler validates large standalone modules one function at a time."""
    if platform.machine() not in ("x86_64", "amd64"):
        return
    module = root / "widths.wasm"
    binary = root / "widths"
    for expression, expected in (("drop i32x4.extract_lane 1", 567),
                                 ("i32.const 0 select i32x4.extract_lane 3", 888)):
        # Same computation on both compiler paths. The parallel path requires
        # at least 16 functions and 128 KiB of input.
        wat = f"""(module {"(func)" * 15}
          (func (export "_start") (result i32)
            v128.const i32x4 123 567 890 345
            v128.const i32x4 222 444 666 888
            {expression} i32.const {expected} i32.ne))"""
        subprocess.run(["wat2wasm", "-", "-o", module], input=wat, text=True, check=True)
        raw = module.read_bytes()
        for suffix in (b"", padding):
            module.write_bytes(raw + suffix)
            subprocess.run([compiler, module, "--backend", "x64", "-o", binary], check=True, timeout=30)
            binary.chmod(0o700)
            subprocess.run([binary], check=True, timeout=5)
    print("[PASS] standalone SIMD drop and select in small and parallel x64 builds")


def check_scalar_arithmetic(compiler, root, padding):
    """Preserve live SIMD operands across nested scalar ops, including spills."""
    if platform.machine() not in ("x86_64", "amd64"):
        return
    module = root / "arithmetic.wasm"
    binary = root / "arithmetic"
    for scalar, bits in (("f32", "i32"), ("f64", "i64")):
        live = "\n".join(f"local.get 2 i32x4.splat v128.const i32x4 {i} 0 0 0 i32x4.add" for i in range(6))
        checks = "\n".join(f"i32x4.extract_lane 0 i32.const {i+7} i32.ne if unreachable end"
                           for i in reversed(range(6)))
        wat = f"""(module {"(func)" * 15}
          (func $probe (param {scalar} {scalar} i32) (result i32) (local $t {scalar})
            {live}
            ;; Keep the old value of t below an expression that overwrites it.
            local.get 0 local.tee $t drop
            local.get $t
            {scalar}.const 0 {scalar}.const 0 {scalar}.div local.tee $t
            {scalar}.const -13 local.get $t local.get $t {scalar}.eq select
            {scalar}.const -13 {scalar}.ne if unreachable end
            local.get 0 {scalar}.ne if unreachable end
            local.get $t local.get $t {scalar}.eq if unreachable end
            ;; Ordered results retain the sign of zero.
            {scalar}.const -0 local.get 0 {scalar}.mul local.tee $t
            {scalar}.const 1 local.get $t local.get $t {scalar}.eq select
            {bits}.reinterpret_{scalar} {bits}.const 0 {bits}.ge_s if unreachable end
            ;; Feed results into both operand positions. Read t again afterward.
            {scalar}.const 24
            local.get 0 local.get 1 {scalar}.sub local.set $t
            local.get 0 local.get $t {scalar}.sub {scalar}.const 2 {scalar}.mul
            {scalar}.div local.get $t {scalar}.add {scalar}.const 7 {scalar}.ne if unreachable end
            local.get 0 local.get 1 {scalar}.sub
            local.get 0 local.get 1 {scalar}.add {scalar}.mul
            local.get 1 {scalar}.div {scalar}.const 9 {scalar}.ne if unreachable end
            {checks}
            {scalar}.const -0 local.get 0 {scalar}.mul {bits}.reinterpret_{scalar}
            {bits}.const 0 {bits}.ge_s)
          (func (export "_start") (result i32)
            {scalar}.const 6 {scalar}.const 3 i32.const 7 call $probe))"""
        subprocess.run(["wat2wasm", "-", "-o", module], input=wat, text=True, check=True)
        raw = module.read_bytes()
        for suffix in (b"", padding):
            module.write_bytes(raw + suffix)
            subprocess.run([compiler, module, "--backend", "x64", "-o", binary], check=True, timeout=30)
            binary.chmod(0o700)
            subprocess.run([binary], check=True, timeout=5)
    print("[PASS] nested x64 f32/f64 arithmetic, signed zero and six live vectors")


def check_simd_rounding(compiler, root):
    """Keep scalar arguments live across the lane rounding used by Gdev's camera."""
    if platform.machine() not in ("x86_64", "amd64"):
        return
    module = root / "round.wasm"
    binary = root / "round"
    for scalar, vector in (("f32", "f32x4"), ("f64", "f64x2")):
        for mode, expected in (("floor", 1), ("ceil", 2), ("trunc", 1), ("nearest", 2)):
            wat = f"""(module
              (func $probe (param i32 i32 i32) (result i32)
                {scalar}.const 1.5 {vector}.splat {vector}.{mode}
                {vector}.extract_lane 0 {scalar}.const {expected} {scalar}.ne
                local.get 0 local.get 1 i32.add local.get 2 i32.add i32.const 24 i32.ne i32.or
                local.get 0 local.get 1 i32.mul local.get 2 i32.mul i32.const 504 i32.ne i32.or)
              (func (export "_start") (result i32)
                i32.const 7 i32.const 8 i32.const 9 call $probe))"""
            subprocess.run(["wat2wasm", "-", "-o", module], input=wat, text=True, check=True)
            subprocess.run([compiler, module, "--backend", "x64", "-o", binary], check=True, timeout=30)
            binary.chmod(0o700)
            assert subprocess.run([binary], timeout=5).returncode == 0, (vector, mode)
    print("[PASS] scalar arguments across all x64 f32x4 and f64x2 rounding modes")


def check_cpu_packages(pen, bundle, root, invoke, qemu):
    """Run both halves of a shipped game on CPUs older than the builder."""
    for level, model in [(2, "Nehalem"), (3, "Haswell-v4")]:
        target = root / f"shipping-v{level}"
        invoke(pen, "build", "--cpu", f"x86-64-v{level}", "--game", bundle, "--out", target)
        shutil.copyfile(root / "live.penrec", target / "live.penrec")
        # Keep the actual launcher, callbacks, guest library and request pipes.
        # Both executables must start with the target's instruction set.
        for name in ("pen", "pen-guest"):
            binary = target / name
            binary.rename(target / (name + ".elf"))
            binary.write_text(f'#!/bin/sh\nexec {shlex.quote(qemu)} -cpu "$TEST_CPU" "$0.elf" "$@"\n')
            binary.chmod(0o755)
        args = ("WTIME_AOT_BIN=/nonexistent", "./play", "--headless", "--replay", "live.penrec",
                "--shot", "play.png", "--size", "320x240")
        invoke("env", f"TEST_CPU={model}", *args, cwd=target)
        assert (target / "play.png").read_bytes() == (root / "vm.png").read_bytes(), model
        if level == 3:
            refused = invoke("env", "TEST_CPU=Nehalem", *args, cwd=target, ok=False)
            assert "requires CPU features" in refused.stderr and "--cpu" in refused.stderr, refused
    print("[PASS] packaged player and AOT worker on Nehalem and Haswell, incompatible CPU refusal")


def check_game_aot(pen, bundle, tmp):
    if not Path(pen).with_name("pen-guest").exists():
        print("[SKIP] Linux guest worker (build with --guest-aot)")
        return
    root = Path(tmp) / "compiled guest"
    root.mkdir()

    cache = root / "cache"
    env = dict(os.environ, XDG_CACHE_HOME=str(cache))

    def invoke(*args, ok=True, cwd=root):
        result = subprocess.run(args, cwd=cwd, env=env, text=True, capture_output=True, timeout=30)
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

    # Count actual compiler invocations, including replacements at the same
    # path. A hit must still launch a fresh session with matching output.
    store = cache / "pen/wasm/guest-v1"
    # Tiny games skip the disk cache. Include a valid 128 KiB custom section
    # in this fixture to exercise the same path as the two large Squid games.
    large = shutil.copytree(bundle, root / "large")
    padding = b"\0\x80\x80\x08" + bytes(128 * 1024)
    tool = env.get("WTIME_AOT_BIN") or str(Path(pen).with_name("test-compiler").resolve())
    check_simd_widths(tool, root, padding)
    check_simd_rounding(tool, root)
    check_scalar_arithmetic(tool, root, padding)
    (large / "game.wasm").write_bytes(original + padding)
    invoke(pen, "run", large, "--aot", "--frames", "2")
    entries = set(store.iterdir())
    compiler = root / "compiler"
    calls = root / "calls"
    compiler.write_text('#!/bin/sh\necho build >> "$CALLS"\nexec "$COMPILER" "$@"\n')
    compiler.chmod(0o700)
    # The Goose launcher stays the same when only the compiler ELF changes.
    payload = compiler.with_suffix(".elf")
    payload.write_bytes(b"first build")
    env.update(COMPILER=tool,
               CALLS=str(calls), WTIME_AOT_BIN=str(compiler))

    def playback(builds, *flags):
        played = invoke(pen, "run", large, "--aot", "--replay", "live.penrec", "--size", "320x240", *flags)
        assert replay.stdout.split("fnv1a=")[1].split()[0] in played.stdout
        assert calls.read_text().splitlines() == ["build"] * builds

    playback(1)
    playback(1)
    entry, = set(store.iterdir()) - entries
    damaged = bytearray(entry.read_bytes())
    damaged[0] ^= 1
    entry.write_bytes(damaged)
    playback(2, "--no-wasm-cache")
    assert entry.read_bytes() == damaged
    playback(3)
    playback(3)
    compiler.write_text(compiler.read_text() + "# rebuilt\n")
    playback(4)
    assert len(set(store.iterdir()) - entries) == 2
    payload.write_bytes(b"next build")
    playback(5)
    playback(5)
    assert len(set(store.iterdir()) - entries) == 3
    invoke(pen, "clean")
    assert not store.exists()
    playback(6, "--no-wasm-cache")
    assert not store.exists()
    env = dict(os.environ, XDG_CACHE_HOME=str(cache))
    print("[PASS] compiled guest reuse, compiler change, corruption recovery, bypass and clean")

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
        if qemu := os.environ.get("QEMU_X86_64"):
            check_cpu_packages(pen, bundle, root, invoke, qemu)
    (target / "live.penrec").write_bytes((root / "live.penrec").read_bytes())
    invoke("env", "WTIME_AOT_BIN=/nonexistent", "./play", "--headless", "--replay", "live.penrec",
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
    # A worker-capable development build should leave plain reactors,
    # uncached runs and diagnostics on the interpreter. Count real builds
    # instead of inferring the engine from runtime or log messages.
    selected = root / "selected"
    env.update(COMPILER=tool, CALLS=str(selected), WTIME_AOT_BIN=str(compiler))
    env.pop("PEN_WTIME_AOT", None)
    invoke(pen, "--game", bundle, "--headless", "--frames", "2")
    invoke(pen, "run", squid, "--headless", "--no-wasm-cache", "--frames", "2")
    invoke(pen, "packets", "default-packets", "--game", squid, "--frames", "3")
    for value in ("0", "False", ""):
        env["PEN_WTIME_AOT"] = value
        invoke(pen, "run", squid, "--headless", "--frames", "3", "--record-input", "vm.penrec")
    assert not selected.exists()
    env.pop("PEN_WTIME_AOT")
    invoke(pen, "--game", squid, "--headless", "--frames", "3", "--record-input", "selected.penrec")
    assert selected.read_text().splitlines() == ["build"]
    assert (root / "vm.penrec").read_bytes() == (root / "selected.penrec").read_bytes()
    invoke(pen, "run", squid, "--headless", "--replay", "selected.penrec")
    assert selected.read_text().splitlines() == ["build"] * 2
    env["PEN_WTIME_AOT"] = "1"
    invoke(pen, "packets", "selected-packets", "--game", squid, "--frames", "3")
    assert selected.read_text().splitlines() == ["build"] * 3
    for name in ("native.snapshot", "hashes.txt"):
        assert (root / "default-packets" / name).read_bytes() == (root / "selected-packets" / name).read_bytes()
    env["PEN_WTIME_AOT"] = "0"
    invoke(pen, "run", squid, "--headless", "--aot", "--frames", "3", "--record-input", "aot.penrec")
    assert selected.read_text().splitlines() == ["build"] * 4
    assert (root / "vm.penrec").read_bytes() == (root / "aot.penrec").read_bytes()
    print("[PASS] automatic guest compiler selection, replay, diagnostics and explicit overrides")
    handshake = struct.pack("<ff", 4670544, 2)
    raw = (squid / "game.wasm").read_bytes()
    assert raw.count(handshake) == 1
    (squid / "game.wasm").write_bytes(raw.replace(handshake, bytes(8)) + padding)
    bad = invoke(pen, "run", squid, "--frames", "2", "--aot", ok=False)
    assert "invalid game program handshake" in bad.stderr and not list(store.iterdir()), bad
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
