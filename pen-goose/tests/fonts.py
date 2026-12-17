"""Original OpenType fixtures. No system fonts or Python font library."""
import hashlib
import json
import struct
import zlib
from pathlib import Path


def compact_outlines(v2):
    """Cubic contours with hints, both subroutine types and a CFF2 blend."""
    def index(*items):
        count = struct.pack(">I" if v2 else ">H", len(items))
        if not items:
            return count
        offsets = [1]
        for item in items:
            offsets.append(offsets[-1] + len(item))
        return count + b"\x01" + bytes(offsets) + b"".join(items)

    def number(n):
        return b"\x1d" + struct.pack(">I", n)

    def operands(*args):
        return b"".join(bytes([n + 139]) if -107 <= n <= 107 else b"\x1c" + struct.pack(">h", n) for n in args)

    # A global curve draws the shoulder and a local subroutine closes the right side.
    ret = b"" if v2 else b"\x0b"
    end = b"" if v2 else b"\x0e"
    globals_ = index(operands(100, 200, 320, 200, 170, -200) + b"\x08" + ret)
    local = index(operands(60, -700, -650, 200) + b"\x05" + ret)
    private = number(6) + b"\x13"
    hint = operands(0, 100) + b"\x01\x13\x80"
    start = operands(40, 0) + b"\x15"
    height = operands(500, 140, 1) + b"\x10" if v2 else operands(500)
    shoulder = hint + start + height + b"\x07" + operands(-107) + b"\x1d" + operands(-107) + b"\x0a"
    # Two alternating horizontal/vertical cubics with a final extra coordinate.
    loop = start + operands(120, 110, 110, 100, 210, 230, 0, 100, 10) + b"\x1f"
    chars = index(end, end, shoulder + end, loop + end)
    if v2:
        # A one-axis store and a single font dictionary for every glyph.
        header = b"\x02\x00\x05\x00\x13"
        store = struct.pack(">HIHI9H", 1, 12, 1, 22, 1, 1, 0, 16384, 16384, 0, 0, 1, 0)
        variation = struct.pack(">H", len(store)) + store
        at = len(header) + 19 + len(globals_)
        fd = at + len(chars) + len(variation)
        fonts = index(number(6) + number(fd + 18) + b"\x12")
        top = number(at) + b"\x11" + number(at + len(chars)) + b"\x18" + number(fd) + b"\x0c\x24"
        return header + top + globals_ + chars + variation + fonts + private + local

    # StandardEncoding A and acute map to glyphs 2 and 4 via the charset.
    # The matrix uses decimal 0.001 and exponential 2e-4 to shear the ink.
    composite = operands(60, 780, 65, 194) + end
    chars = index(end, end, shoulder + end, composite, loop + end)
    charset = struct.pack(">BHHHH", 0, 1, 34, 35, 125)
    one = b"\x1e\xa0\x01\xff"
    matrix = one + operands(0) + b"\x1e\x2c\x4f" + one + operands(0, 0) + b"\x0c\x07"
    header = b"\x01\x00\x04\x04" + index(b"Test")
    at = len(header) + 28 + len(matrix) + len(index()) + len(globals_)
    top = index(matrix + number(at) + b"\x0f" + number(at + len(charset)) + b"\x11"
                + number(6) + number(at + len(charset) + len(chars)) + b"\x12")
    return header + top + index() + globals_ + charset + chars + private + local


def fixture_font(mapping=None, compact=0):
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
    if compact:
        for tag in (b"loca", b"glyf", b"gvar"):
            del tables[tag]
        tables[b"maxp"] = long(0x5000) + u(5 if compact == 1 else 4)
        if compact == 1:
            tables[b"hmtx"] += u(0)
        tables[b"CFF2" if compact == 2 else b"CFF "] = compact_outlines(compact == 2)
    directory = (b"OTTO" if compact else long(65536)) + u(len(tables), 128, 3, 16)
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

    # Cover the static accent and the variable shoulder at two weights.
    # Hashes are uncompressed RGBA from Rust Pen.
    font = folder / "test.otf"
    static = "4d53876c938124ee7f761d64a77860f70fadaed331a00433f582a7064623cd41"
    default = "59014a435869ef59314060dbc89a42278f11178745ee123a8b106ff5c6e99481"
    varied = "01b5e30732c0e3d88ba601dd63af9623342b3fd7895f46194db2526a15d53c00"
    for version, weight, digest in [(1, 300, static), (2, 300, default), (2, 600, varied)]:
        font.write_bytes(fixture_font(compact=version))
        run([pen, "font", str(font), "--em", "32", "--width", "128", "--weight",
             str(weight), "--chars", "A 🍀"])
        data = out.read_bytes()
        off, size = struct.unpack_from("<QQ", data, 80)
        assert hashlib.sha256(zlib.decompress(data[off:off+size])).hexdigest() == digest
    # A missing local subroutine must leave the last atlas untouched.
    original = font.read_bytes()
    broken = original.replace(b"\x20\x0a", b"\x21\x0a", 1)
    assert broken != original
    font.write_bytes(broken)
    assert run([pen, "font", str(font), "--chars", "A"], check=False).returncode == 1
    assert out.read_bytes() == data
    print("[PASS] CFF and CFF2 subroutines, blends, cubic curves and rejected outline")
