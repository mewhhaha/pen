"""Verify trap reports at the guest boundary and before module activation."""

import struct
import subprocess
from pathlib import Path

from services import make_guest


def section(name, body):
    data = bytes([len(name)]) + name + body
    assert len(data) < 128
    return bytes([0, len(data)]) + data


def sites(kind=1, message=b"Bench seat"):
    return b"\x01" + struct.pack("<IBIIII", 1, kind, 4, 12, 34, len(message)) + message


def trap_game(game):
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    make_guest(game, [], live_tick="i32.const 772 i32.const 1 i32.store unreachable")
    path = game / "game.wasm"
    wasm = path.read_bytes()
    path.write_bytes(wasm + section(b"squid:traps", sites()))
    return wasm


def check_bulk(pen, tmp):
    # A passive segment, two overlapping moves, a disjoint move and a fill
    # ending exactly at the memory boundary. Zero length still checks bounds.
    path = Path(tmp) / "bulk.wasm"
    source = r"""(module
      (memory (export "memory") 1)
      (data $digits "0123456789")
      (func (export "check") (result i32)
        i32.const 101 i32.const 1 i32.const 8 memory.init $digits
        data.drop $digits
        i32.const 104 i32.const 101 i32.const 8 memory.copy
        i32.const 99 i32.const 104 i32.const 8 memory.copy
        i32.const 65527 i32.const 99 i32.const 8 memory.copy
        i32.const 65535 i32.const 0x141 i32.const 1 memory.fill
        i32.const 65536 i32.const 65536 i32.const 0 memory.copy
        i32.const 65527 i64.load i64.const 0x3837363534333231 i64.eq
        i32.const 65535 i32.load8_u i32.const 65 i32.eq i32.and)
      (func (export "past")
        i32.const 0 i32.const 65537 i32.const 0 memory.copy)
      (func (export "end")
        i32.const 65535 i32.const 0 i32.const 2 memory.fill))"""
    subprocess.run(["wat2wasm", "-", "-o", path], input=source, text=True, check=True)
    tests = b"\x01\x03"
    for mode, name in [(0, b"check"), (1, b"past"), (1, b"end")]:
        tests += bytes([mode]) + (bytes([len(name)]) + name) * 2 + b"\x04bulk\x01"
    path.write_bytes(path.read_bytes() + section(b"squid:tests", tests))
    result = subprocess.run([pen, "test-guest", path], text=True, capture_output=True, timeout=10)
    assert result.returncode == 0 and "3 passed, 0 failed" in result.stdout, result
    print("[PASS] passive segment, overlapping bulk copies in both directions and memory limits")


def check_traps(pen, tmp):
    check_bulk(pen, tmp)
    game = Path(tmp) / "trap-game"
    wasm = trap_game(game)
    path = game / "game.wasm"
    modes = [()]
    if Path(pen).with_name("pen-guest").is_file():
        modes.append(("--aot",))

    def fail(*args):
        p = subprocess.run([pen, *args], text=True, capture_output=True, check=False, timeout=20)
        assert p.returncode == 1, p
        return p.stdout + p.stderr

    for mode in modes:
        error = fail("run", game, *mode, "--frames", "1")
        assert 'panic: "Bench seat"' in error, error

    # A reset hook or active data segment may have left a previous ID.
    # This export traps without recording a site. The following export
    # writes its own ID and a bounds trap with no explicit message.
    for stale in (True, False):
        body = "" if stale else "i32.const 772 i32.const 1 i32.store"
        source = f"""(module
            (memory (export "squid:memory") 1)
            (data (i32.const 772) "\\01\\00\\00\\00")
            (func (export "test") (param i32) (result i32) {body} unreachable))"""
        subprocess.run(["wat2wasm", "-", "-o", path], input=source, text=True, check=True)
        data = path.read_bytes()
        data += section(b"squid:abi", b"\x08\x01\x04test\x00\x00\x00")
        data += section(b"squid:tests", b"\x01\x01\x00\x04test\x04test\x04a.sq\x01")
        data += section(b"squid:traps", sites(2, b""))
        path.write_bytes(data)
        for mode in modes:
            result = fail("test-guest", *mode, path)
            assert "FAIL" in result and ("index out of bounds" in result) != stale, result

    for payload in (
        sites(4),
        sites(0),
        sites(message=b"\xff"),
        sites()[:-1],
        sites() + b"x",
        b"\x02",
        b"\x01" + b"\xff" * 4,
    ):
        path.write_bytes(wasm + section(b"squid:traps", payload))
        assert "squid:traps" in fail("inspect", path)
    path.write_bytes(wasm + section(b"squid:traps", b"\x01" + bytes(4)) * 2)
    assert "more than one squid:traps" in fail("inspect", path)
    print("[PASS] guest trap provenance, stale site isolation and invalid metadata")
