"""Differential checks for the interpreter against Node's WebAssembly engine.

Execute one module to collect the native result bytes. In a second module,
compare each result inside the guest, via Pen's ordinary test-guest command.
This covers every SIMD and relaxed SIMD opcode without a SIMD host ABI.
"""

import random
import struct
import subprocess
from pathlib import Path

from plugins import leb, section


def op(code):
    return b"\xfd" + leb(code)


def vector(data):
    return op(12) + data


def string(value):
    return leb(len(value)) + value


def expression(n, row, rng):
    a, b, c = (rng.randbytes(16) for _ in range(3))
    if row == 0:
        a = b"\x00\x80\xff\x7f\x00\x00\x00\x80" * 2
        b = b"\x00\x80\x80\x7f\xff\xff\xff\xff" * 2

    # An unaligned address plus a nonzero offset. Read the surrounding
    # bytes back for stores so an over-wide store fails the comparison.
    address = b"\x41" + leb(128)
    seed = address + vector(a) + op(11) + b"\0\0"
    if n <= 10 or n in (92, 93):
        return seed + address + op(n) + b"\0\1"
    if n == 11:
        return seed + address + op(0) + b"\0\0"
    if n == 12:
        return vector(a)
    if n == 13:
        return vector(a) + vector(b) + op(n) + bytes(rng.sample(range(32), 16))
    if 84 <= n <= 91:
        lanes = 16 >> ((n - 84) % 4)
        lane = (0, lanes - 1, lanes // 2, 1)[row]
        expr = seed + address + vector(b) + op(n) + bytes([0, 1, lane])
        return expr if n < 88 else expr + address + op(0) + b"\0\0"

    if 15 <= n <= 34:
        kind = n - 15 if n <= 20 else (0, 0, 0, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5)[n - 21]
        lanes = (16, 8, 4, 2, 4, 2)[kind]
        scalar = (
            b"\x41\x65",
            b"\x41\x65",
            b"\x41\x65",
            b"\x42\x65",
            b"\x43" + struct.pack("<f", 1.25),
            b"\x44" + struct.pack("<d", -9.75),
        )[kind]
        if n <= 20:
            return scalar + op(n)
        lane = bytes([(0, lanes - 1, lanes // 2, 1)[row]])
        if n in (23, 26, 28, 30, 32, 34):
            return vector(a) + scalar + op(n) + lane
        return vector(a) + op(n) + lane + op(max(17, 15 + kind))

    # Use finite inputs and exactly representable multiply-adds. Avoid
    # implementation-dependent NaN payloads, out-of-range relaxed conversions
    # and relaxed rounding choices.
    if n in (*range(65, 71), 95, 103, 104, 105, 106, *range(224, 236), 248, 249, 257, 258, 261, 262, 269, 270):
        a = struct.pack("<4f", 1.25, 4.5, -0.0, 9)
        b = struct.pack("<4f", 2.0, -8.0, 1.0, 0.5)
        c = struct.pack("<4f", 3.0, 1.0, 0.5, 2.0)
        if row == 1 and n != 227:
            a = struct.pack("<4f", -0.2, -0.5, -1.5, 2.5)
        if row == 2 and n not in (227, 257, 258, 261, 262):
            a = struct.pack("<4f", 2**33, -(2**33), 2**31, 2**24)
    if n in (*range(71, 77), 94, 116, 117, 122, 148, *range(236, 248), 252, 253, 259, 260, 263, 264, 271, 272):
        a = struct.pack("<2d", 1.25, 4.5)
        b = struct.pack("<2d", 2.0, -8.0)
        c = struct.pack("<2d", 3.0, 1.0)
        if row == 1 and n != 239:
            a = struct.pack("<2d", -0.2, -0.5)
        if row == 2 and n not in (239, 259, 260, 263, 264):
            a = struct.pack("<2d", 2**33, -(2**33))
    if row == 3 and n in (106, 232, 233):
        a = struct.pack("<I", 0x7FA00000) * 4
    if row == 3 and n in (148, 244, 245):
        a = struct.pack("<Q", 0x7FF4000000000000) * 2
    if n == 256:
        b = bytes(range(15, -1, -1))
    if 265 <= n <= 268:
        c = bytes(8) + bytes([255]) * 8
    if n == 273:
        a = bytes(v & 127 for v in a)
    if n in (274, 275):
        b = bytes(v & 63 for v in b)

    if n in (83, 99, 100, 131, 132, 163, 164, 195, 196):
        return vector(a) + op(n) + op(17)
    unary = {77, *range(94, 99), *range(103, 107), 116, 117, 122, *range(124, 130), 148}
    unary.update({160, 161, 192, 193, 224, 225, 227, 236, 237, 239, *range(248, 256), *range(257, 261)})
    for base in (135, 167, 199):
        unary.update(range(base, base + 4))
    if n in unary:
        return vector(a) + op(n)
    if n in (107, 108, 109, 139, 140, 141, 171, 172, 173, 203, 204, 205):
        return vector(a) + b"\x41" + bytes([(0, 1, 7, 37)[row]]) + op(n)
    if n in (82, *range(261, 269), 275):
        return vector(a) + vector(b) + vector(c) + op(n)
    return vector(a) + vector(b) + op(n)


def module(ops, expected=None):
    rng = random.Random(437)
    bodies, exports, checks = [], [], []
    for index, n in enumerate(ops):
        body = bytearray(b"\0")
        for row in range(4):
            expr = expression(n, row, rng)
            # Signaling NaNs must become quiet. Ignore sign and optional payload.
            if row == 3 and n in (106, 232, 233):
                expr += vector(struct.pack("<I", 0x7FC00000) * 4) + op(78)
            if row == 3 and n in (148, 244, 245):
                expr += vector(struct.pack("<Q", 0x7FF8000000000000) * 2) + op(78)
            if expected is None:
                body += b"\x41" + bytes([16 * row]) + expr + op(11) + b"\x04\0"
            else:
                start = index * 64 + row * 16
                # XOR, any_true, then return false on differing bits.
                body += (
                    expr + vector(expected[start : start + 16]) + op(81) + op(83) + b"\x04\x40\x41\0\x0f\x0b"
                )
        body += b"\x41\1\x0b"
        name = string(f"simd_{n:03x}".encode())
        exports.append(name + b"\0" + leb(index))
        bodies.append(string(body))
        checks.append(b"\0" + name + name + string(b"simd") + leb(n + 1))
    return (
        b"\0asm\1\0\0\0"
        + section(1, b"\1\x60\0\1\x7f")
        + section(3, leb(len(ops)) + bytes(len(ops)))
        + section(5, b"\1\0\1")
        + section(7, leb(len(ops) + 1) + string(b"memory") + b"\2\0" + b"".join(exports))
        + section(10, leb(len(ops)) + b"".join(bodies))
        + section(0, string(b"squid:tests") + b"\1" + leb(len(ops)) + b"".join(checks))
    )


def check_simd(pen, tmp):
    reserved = {
        154,
        162,
        165,
        166,
        175,
        176,
        *range(178, 181),
        187,
        194,
        197,
        198,
        207,
        208,
        *range(210, 213),
        226,
        238,
    }
    ops = sorted(set(range(276)) - reserved)
    collect = """
    const bytes = require('node:fs').readFileSync(0);
    const {exports: guest} = new WebAssembly.Instance(new WebAssembly.Module(bytes));
    for (const f of Object.values(guest)) {
      if (typeof f !== 'function') continue;
      f();
      process.stdout.write(Buffer.from(new Uint8Array(guest.memory.buffer, 0, 64)));
    }
    """
    expected = subprocess.check_output(["node", "-e", collect], input=module(ops))
    assert len(expected) == len(ops) * 64
    game = Path(tmp) / "simd.wasm"
    game.write_bytes(module(ops, expected))
    run = subprocess.run([pen, "test-guest", game], check=False, capture_output=True, text=True, timeout=30)
    log = run.stdout + run.stderr
    assert run.returncode == 0 and "256 passed, 0 failed" in log, [
        line for line in log.splitlines() if not line.startswith("PASS")
    ]
    print("[PASS] 256 Wasm SIMD and relaxed SIMD instructions against V8")
