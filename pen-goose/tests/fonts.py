"""An original, tiny TrueType fixture. No system fonts or Python font library."""
import hashlib
import json
from pathlib import Path
import struct
import zlib


def fixture_font(mapping=None):
    def u(*values):
        return struct.pack(">" + "H"*len(values), *values)

    def signed(*values):
        return struct.pack(">" + "h"*len(values), *values)

    def long(*values):
        return struct.pack(">" + "I"*len(values), *values)

    # Glyph 2 has a curved shoulder and a triangular counter. Glyph 3
    # references it twice, once scaled to half size and translated.
    points = [(40, 0), (40, 768), (768, 768), (768, 384), (768, 0),
              (200, 150), (500, 300), (200, 500)]
    simple = signed(2, 40, 0, 768, 768) + u(4, 7, 0)
    simple += bytes([1, 1, 0, 1, 1, 1, 1, 1])
    for axis in (0, 1):
        simple += signed(*(p[axis] - (points[i-1][axis] if i else 0)
                           for i, p in enumerate(points)))
    composite = signed(-1, 40, 0, 1200, 768) + u(35, 2, 0, 0, 11, 2, 816, 0, 8192)
    cmap = long(32, 32, 1, 65, 65, 2, 0x1F340, 0x1F340, 3)
    head = long(65536, 65536, 0, 0x5F0F3CF5) + u(0, 1024) + bytes(30) + u(1, 0)
    hhea = long(65536) + signed(900, -200) + bytes(26) + u(4)
    axis = b"wght" + long(300 << 16, 300 << 16, 700 << 16) + u(0, 256)
    # Private point list covering all 8 vertices and 4 phantom points.
    deltas = bytes([0, 11, 0, 0, 40, 80, 80, 10, 4, 10, 0, 80, 0, 0, 139])
    variation = u(1, 10, len(deltas), 0xA000, 16384) + deltas
    tables = {
        b"cmap": u(0, 1, 3, 10) + long(12) + u(12, 0) + long(16+len(cmap), 0, 3) + cmap,
        b"head": head, b"hhea": hhea, b"hmtx": u(512, 0, 300, 0, 800, 40, 1260, 40),
        b"maxp": long(65536) + u(4) + bytes(26), b"glyf": simple + composite,
        b"loca": long(0, 0, 0, len(simple), len(simple)+len(composite)),
        b"fvar": u(1, 0, 16, 2, 1, 20, 0, 8) + axis,
        b"gvar": u(1, 0, 1, 0) + long(40) + u(4, 1) + long(40)
                 + long(0, 0, 0, len(variation), len(variation)) + variation,
    }
    if mapping is not None:
        # Two supports overlap. A mixed word/byte row supplies advance
        # widths and a long/word row varies the global line metrics.
        regions = u(1, 2, 0, 16384, 16384, 0, 8192, 16384)
        rows = u(4, 1, 2, 0, 1) + b"".join(struct.pack(">hb", x, y)
            for x, y in [(0, 0), (-19, 3), (12, -4), (110, 18)])
        wide = u(2, 0x8001, 2, 0, 1) + struct.pack(">ihih", 75, -5, -19, 7)
        start = 16 + len(regions)
        store = u(1) + long(16) + u(2) + long(start, start + len(rows)) + regions + rows + wide
        tables[b"HVAR"] = u(1, 0) + long(20, 20 + len(store) if mapping else 0, 0, 0) + store + mapping
        tables[b"MVAR"] = u(1, 0, 0, 8, 2, 28) + b"hasc" + u(1, 0) + b"hdsc" + u(1, 1) + store
    directory = long(65536) + u(len(tables), 128, 3, 16)
    payload = b""
    for tag, data in sorted(tables.items()):
        directory += tag + long(0, 12+16*len(tables)+len(payload), len(data))
        payload += data + bytes(-len(data) % 4)
    return directory + payload


def check_font(tmp, pen, run):
    folder = Path(tmp) / "distance fields"
    folder.mkdir()
    font = folder / "test.ttf"
    font.write_bytes(fixture_font())
    out = folder / "test.ktx2"
    stale = [folder / f"test.{family}.ktx2" for family in ("bc7", "astc", "etc2", "rgba")]
    for path in stale:
        path.write_bytes(b"old")
    # Hash the uncompressed RGBA level produced by Rust Pen, independent
    # of the choice of zlib encoder or the layout of its metadata.
    expected = {
        300: "d6dbba0dc8dbf15ca2a2fb610c3ccec91322277e5c505462121cf8b941db9847",
        600: "5af9a99deec4d718127d27b65f67c10ffd447598ca7c66ae33589b603433f2be",
    }
    for weight, digest in expected.items():
        run([pen, "font", str(font), "--em", "32", "--width", "64", "--weight",
             str(weight), "--chars", "A 🍀AAq"])
        assert not any(path.exists() for path in stale)
        data = out.read_bytes()
        assert struct.unpack_from("<9I", data, 12) == (37, 1, 64, 128, 0, 0, 1, 1, 3)
        off, size, raw = struct.unpack_from("<QQQ", data, 80)
        pixels = zlib.decompress(data[off:off+size])
        assert len(pixels) == raw == 64*128*4 and hashlib.sha256(pixels).hexdigest() == digest
        metrics = json.loads(out.with_suffix(".json").read_text())
        assert metrics["atlas"] == out.name and metrics["spread"] == 0.125
        assert [g["code"] for g in metrics["glyphs"]] == [65, 32, 0x1F340]
        a, space, composite = metrics["glyphs"]
        assert a["advance"] == (800 if weight == 300 else 860)/1024
        assert space["width"] == 0 and space["advance"] == 300/1024
        assert composite["v0"] == a["v1"] == 34/128
    # Rust Pen uses HVAR even when gvar has different phantom deltas.
    # Both short maps repeat the last entry for the composite glyph.
    for mapping, advances in [
        (b"", [807, 287, 1352]),
        (bytes([0, 1, 0, 3, 0, 2, 1]), [787, 307, 1247]),
        (struct.pack(">BBIHHH", 1, 0x13, 3, 3, 2, 1), [787, 307, 1247]),
    ]:
        font.write_bytes(fixture_font(mapping))
        run([pen, "font", str(font), "--em", "32", "--width", "64", "--weight", "600", "--chars", "A 🍀"])
        metrics = json.loads(out.with_suffix(".json").read_text())
        assert [g["advance"] * 1024 for g in metrics["glyphs"]] == advances
        assert (metrics["ascent"] * 1024, metrics["descent"] * 1024) == (954, 211)
        assert out.read_bytes() == data
    for args in (["--width", "8"], ["--range", "0"], ["--out", str(stale[1])]):
        assert run([pen, "font", str(font), *args], check=False).returncode == 1
    font.write_bytes(fixture_font()[:100])
    assert run([pen, "font", str(font)], check=False).returncode == 1
    assert out.read_bytes() == data
    print("[PASS] TrueType curves, composite and variable glyphs, MTSDF pixels and placement")
