"""Check binary shipping metadata independently of the runtime's decoder."""

import base64
import hashlib
import json
import shutil
import subprocess
from pathlib import Path


def leb(n):
    return bytes([n]) if n < 128 else bytes([128 | (n & 127)]) + leb(n >> 7)


def counted(data):
    return leb(len(data)) + data


def custom(name, data):
    return b"\x00" + counted(counted(name) + data)


def sections(raw):
    pos = 8
    while pos < len(raw):
        kind = raw[pos]
        pos += 1
        length = 0
        shift = 0
        while True:
            b = raw[pos]
            pos += 1
            length |= (b & 127) << shift
            if b < 128:
                break
            shift += 7
        yield kind, raw[pos : pos + length]
        pos += length
    assert pos == len(raw)


def check_optimization(pen, tmp):
    # The first live instruction at byte 41 maps to source line and column zero.
    # DCE removes the unused function preceding main and moves that instruction.
    game = Path(tmp) / "source map"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    (game / "game.json").write_text('{"name":"mapped"}')
    program = bytes.fromhex(
        "0061736d01000000 01060160017f017f 0303020000 070801046d61696e0001 0a0e02040041000b0700200041016a0b"
    )
    abi = custom(b"squid:abi", b"\x08\x01\x04main\x01\x01\0")
    label = custom(b"name", b"\x01\x0d\x01\x01\x0agame.plus1")
    url = b"data:application/json;base64,"
    smap = b'{"version":3,"sources":["src/test.sq"],"names":[],"mappings":"yCAAA"}'
    original = program + abi + label + custom(b"sourceMappingURL", counted(url + base64.b64encode(smap)))
    (game / "game.wasm").write_bytes(original)
    package = game.parent / "optimized"
    cmd = [pen, "build", "--game", game, "--out", package]

    def build(*more, ok=True):
        result = subprocess.run([*cmd, *more], capture_output=True, check=False, timeout=30)
        assert (result.returncode == 0) == ok, result
        return (package / "game/game.wasm").read_bytes()

    assert build("--no-optimize") == original
    if not shutil.which("wasm-opt"):
        assert build() == original
        print("[PASS] package without Binaryen preserves guest bytes")
        return
    optimized = build()
    assert (game / "game.wasm").read_bytes() == original and abi in optimized and b"game.plus1" in optimized
    assert next(data for kind, data in sections(optimized) if kind == 10) == bytes.fromhex("010700200041016a0b")
    (map_section,) = [
        data
        for kind, data in sections(optimized)
        if kind == 0 and data.startswith(counted(b"sourceMappingURL"))
    ]
    mapped = json.loads(base64.b64decode(map_section.split(url)[1]))
    assert mapped["sources"] == ["src/test.sq"] and mapped["mappings"].split(",")[0] == "mCAAA", mapped
    version = subprocess.check_output(["wasm-opt", "--version"]).strip()
    prefix = version + b"; -O3 --all-features --disable-gc --debuginfo\n"
    marker = custom(b"pen:optimization", prefix + b"0" * 64)
    assert optimized.endswith(
        custom(b"pen:optimization", prefix + hashlib.sha256(optimized[: -len(marker)]).hexdigest().encode())
    )
    (game / "game.wasm").write_bytes(optimized)
    assert build() == optimized
    (game / "game.wasm").write_bytes(optimized + optimized[-len(marker) :])
    assert build(ok=False) == optimized
    (game / "game.wasm").write_bytes(program + abi + custom(b"sourceMappingURL", counted(b"debug.map")))
    assert build(ok=False) == optimized
    print("[PASS] guest optimization, embedded map, metadata, idempotence and failure rollback")
