"""Look up locations in the original guest, independently of host code layout."""

import base64
import json
import os
import shutil
import subprocess
from pathlib import Path

from shipping import counted, custom


def vlq(*values):
    alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    text = ""
    for value in values:
        n = abs(value) * 2 + int(value < 0)
        while n >= 32:
            text += alphabet[32 + (n & 31)]
            n >>= 5
        text += alphabet[n]
    return text


def embedded(mapping, sources, root):
    meta = dict(version=3, sources=sources, sourceRoot=root, names=["failed"], mappings=mapping)
    url = b"data:application/json;charset=utf-8;base64,"
    encoded = base64.b64encode(json.dumps(meta, ensure_ascii=False).encode()).rstrip(b"=")
    return custom(b"sourceMappingURL", counted(url + encoded))


def mapped_guest(game):
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    source = """(module
      (import "squid:host/1" "call_array_f32_array_f32"
        (func $exchange (param externref i32) (result i32)))
      (memory (export "squid:memory") 2)
      (func $game.failed i32.const 45 i32.const 0 i32.div_s drop)
      (func $world.run call $game.failed)
      (func (export "main") (param externref) (result i32)
        (if (i32.load (i32.const 128)) (then local.get 0 i32.const 0 call $exchange return))
        call $world.run i32.const 0)
      (func (export "squid:allocate") (param i32) (result i32) i32.const 32768)
      (func (export "squid:reset") (param i32) (result i32) i32.const 0)
      (func (export "squid:finish_invocation") (result i32) i32.const 0))"""
    path = game / "game.wasm"
    subprocess.run(["wat2wasm", "--debug-names", "-", "-o", path], input=source, text=True, check=True)
    data = path.read_bytes()
    # Read the exact division and call positions before adding custom sections.
    fault = data.index(b"\x6d\x1a\x0b\x04\x00\x10\x01\x0b")
    caller = fault + 5
    main = data.index(b"\x10\x02\x41\x00\x0b", caller)
    data += custom(b"squid:abi", b"\x08\x01\x04main\x04\x06\x06\0\0")
    data += custom(b"squid:invocation", b"\x01")
    # The first range starts one byte before the instruction. Change source
    # and go back two lines for its caller. The single-field entry ends it.
    mapping = ",".join((vlq(fault - 1, 0, 41, 4, 0), vlq(caller - fault + 1, 1, -2, 1), vlq(main - caller)))
    path.write_bytes(data + embedded(mapping, ["demo.sq", "world.sq"], "src/"))
    return data, [f"{fault:#x} - game.failed", "at src/demo.sq:42:5", f"{caller:#x} - world.run",
                  "at src/world.sq:40:6", f"{main:#x} - main"]


def check_guest_symbols(pen, tmp):
    game = Path(tmp) / "mapped-trap"
    data, lines = mapped_guest(game)
    modes = [()]
    if Path(pen).with_name("pen-guest").is_file():
        modes.append(("--aot",))

    def error(*args, **env):
        p = subprocess.run([pen, *args], env=dict(os.environ, PEN_WTIME_AOT="0", **env), capture_output=True,
                           timeout=40, text=True)
        assert p.returncode == 1, p
        return p.stdout + p.stderr

    for opts in modes:
        log = error("run", game, "--headless", "--frames", "1", *opts)
        assert "guest backtrace:" in log and log.count("at src/") == 2, log
        assert all(line in log for line in lines), log
        assert [log.index(line) for line in lines] == sorted(log.index(line) for line in lines), log
    # Shipping rewrites the code section and can inline both callees. Look
    # for the original source location in the exported player's crash report.
    if shutil.which("wasm-opt") and Path(pen).with_name("player-bin").is_file():
        for opts in modes:
            runtime = "native" if opts else "vm"
            package = game.parent / f"mapped-{runtime}"
            saves = game.parent / f"crash-{runtime}"
            subprocess.run([pen, "build", "--game", game, "--out", package, *opts], check=True)
            result = subprocess.run([package / "play", "--headless", "--frames", "1", "--data", saves],
                                    capture_output=True, timeout=40, text=True)
            assert result.returncode == 1 and lines[1] in result.stderr, result
            report, = (saves / "crashes").glob("*.txt")
            assert lines[1] in report.read_text(), report

    # Bad optional debug data must not prevent execution or hide the trap.
    malformed = game / "bad.wasm"
    malformed.write_bytes(data + embedded("AAA", ["demo.sq"], "src/"))
    log = error("run", malformed, "--headless", "--frames", "1")
    assert lines[0] in log and "at src/" not in log, log

    # The same names, export fallback and offsets survive without a map.
    plain = game / "plain.wasm"
    plain.write_bytes(data)
    for opts in modes:
        log = error("run", plain, "--headless", "--frames", "1", *opts, SQUID_INLINING="0")
        assert all(line in log for line in lines[::2]) and "at src/" not in log, log

    for instruction in ("i32.const 65535 i32.load drop", "i32.const 65535 v128.load drop",
                        "i32.const 65532 i32.const 0 i32.const 9 memory.fill",
                        "i32.const 0 call_indirect (type $unit)", "unreachable"):
        # Enter a short chain of direct calls either at maximum depth or
        # after all the recursive calls have returned. A tail call replaces
        # the caller, even between two ordinary calls.
        nested = instruction == "unreachable"
        bottom = "call $outer" if nested else ""
        after = "" if nested else "call $outer"
        wasm = game / "unit.wasm"
        source = f"""(module
          (type $unit (func)) (table 1 funcref)
          (memory (export "squid:memory") 1)
          (func $recurse (param i32)
            local.get 0 if local.get 0 i32.const 1 i32.sub call $recurse else {bottom} end)
          (func $deep {instruction})
          (func $tail return_call $deep)
          (func $inner call $tail)
          (func $outer call $inner)
          (func $wrap (local v128) i32.const 77 call $recurse {after})
          (func (export "test") (param i32) (result i32) call $wrap i32.const 1))"""
        subprocess.run(["wat2wasm", "--debug-names", "--enable-tail-call", "-", "-o", wasm], input=source, text=True, check=True)
        body = wasm.read_bytes()
        body += custom(b"squid:abi", b"\x08\x01\x04test\0\0\0")
        body += custom(b"squid:tests", b"\x01\x01\x00\x04test\x04test\x04a.sq\x01")
        wasm.write_bytes(body + embedded(vlq(0, 0, 26, 8), ["λ.sq"], "tests/"))
        results = []
        for opts in modes:
            log = error("test-guest", *opts, wasm)
            assert "guest backtrace:" in log and "at tests/λ.sq:27:9" in log, log
            frames = [s.strip().rstrip(")") for s in log.splitlines() if "0x" in s or "at tests/" in s]
            expected = ["deep", "inner", "outer"] + ["recurse"] * (78 if nested else 0) + ["wrap", "test"]
            # The worker keeps the fault and the 64 nearest callers. On
            # unwind it must restore all the entries displaced by recursion.
            if opts:
                expected = expected[:65]
            assert [s.split(" - ")[-1] for s in frames[::2]] == expected, log
            assert frames[1::2] == ["at tests/λ.sq:27:9"] * len(expected), log
            results.append(frames)
        assert all(r == results[0][:len(r)] for r in results), results
    print("[PASS] mapped guest frames, byte offsets, Unicode, invalid locations and memory traps")
    return game / "game.wasm"
