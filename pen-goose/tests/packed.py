"""Cross-format geometry checks with independent Python encoders."""
import json
from pathlib import Path
import random
import struct
import zlib

from images import shot_pixels
from mesh import IDENTITY, frame, make_frames, prepare_mesh


def packed_mesh(quad, compressed, instances=None):
    """Emit the byte planes from the documented record widths, including a LOD."""
    def records(fmt, values):
        rows = [struct.pack("<" + fmt, *v) for v in values]
        if compressed:
            return b"".join(bytes(plane) for plane in zip(*rows))
        return b"".join(rows)

    def index_bytes(indices):
        return records("H", [(n,) for n in indices])

    flags = 2 | 8 | (16 if instances else 4)
    header = struct.pack("<4sBBHII", b"PMSH", 1, flags, 0, 4, 6)
    vertices = [quad["positions"][3*i:3*i+3] + quad["normals"][3*i:3*i+3] +
                quad["uvs"][2*i:2*i+2] for i in range(4)]
    raw = header + records("8f", vertices) + index_bytes(quad["indices"])
    raw += struct.pack("<IIf", 1, 3, 0.0001) + index_bytes([0, 1, 2])
    if instances:
        raw += struct.pack("<I6f", len(instances), -1, -1, 0, 1, 1, 1)
        raw += records("20f", instances)
    else:
        raw += records("4H4f", [[0, 0, 0, 0, 1, 0, 0, 0]] * 4)
        raw += struct.pack("<IH4sI10f", 1, 4, b"root", 0xffffffff, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1)
        raw += struct.pack("<II16fI", 1, 0, *IDENTITY, 0)
    if not compressed:
        return raw
    return struct.pack("<4sBBHII", b"PMSH", 2, flags, 0, len(raw), 0) + zlib.compress(raw)


def instance_recipe(quad):
    nodes = [{"op": "input", "lane": k} for k in range(3)]
    nodes += [{"op": "random", "index": 2}, {"op": "constant", "value": 0}]
    spec = {"version": 1, "stride": 3, "seed": 7, "random_draws": 2,
            "inputs": [-0.5, 0.25, 0, 0.5, 0.75, 1], "tables": [], "nodes": nodes,
            "output": [0, 1] + [4]*17 + [3]}
    return {**quad, "instances": {"recipe": spec, "min": [-1, -1, 0], "max": [1, 1, 1]}}


def pack_recipe(mesh):
    text = json.dumps(mesh).encode()
    return b"PMRP" + struct.pack("<I", len(text)) + zlib.compress(text)


def check_packed(tmp, run, pen):
    game = Path(tmp) / "packed"
    prepare_mesh(game)
    path = game / "assets/quad.mesh.json"
    quad = json.loads(path.read_text())
    reference = game / "plain.png"

    def capture(name):
        shot = game / f"{name}.png"
        run([pen, "run", str(game), "--frames", "2", "--size", "320x240", "--shot", str(shot)])
        return shot_pixels(shot)

    plain = capture("plain")
    assert reference.is_file() and len(set(plain)) > 2
    raw = packed_mesh(quad, False)
    packed = packed_mesh(quad, True)
    # A sync flush places a stored block between Huffman-coded blocks.
    # Decoding a short end marker must leave the following bytes intact.
    body = zlib.decompress(packed[16:])
    encoder = zlib.compressobj(strategy=zlib.Z_FIXED)
    split = encoder.compress(body[:139]) + encoder.flush(zlib.Z_SYNC_FLUSH)
    split += encoder.compress(body[139:]) + encoder.flush()
    for i, data in enumerate((raw, packed, packed[:16] + split)):
        path.write_bytes(data)
        run([pen, "check", str(game)])
        assert capture(str(i)) == plain
    bad_triangle = bytearray(raw)
    struct.pack_into("<H", bad_triangle, 16+4*32, 4)
    bad_joint = bytearray(raw)
    struct.pack_into("<H", bad_joint, 16+4*32+12+12+6, 1)
    static = {k: quad[k] for k in ("positions", "normals", "uvs", "indices")}
    recipe = instance_recipe(static)
    wrong = pack_recipe(recipe)
    recipe["instances"]["recipe"]["nodes"][0] = {"op": "sin", "input": 1}
    for data in (raw[:-1], raw + b"x", packed[:-1], packed + b"x", packed[:5] + b"\x00" + packed[6:],
                 packed[:8] + struct.pack("<I", len(raw)-1) + packed[12:], bad_triangle, bad_joint,
                 wrong + b"x", pack_recipe(recipe), json.dumps({**quad, "weights": [0]*16}).encode(),
                 json.dumps({**quad, "lods": [{"indices": [0, 1, 2], "error": -1}]}).encode(),
                 json.dumps({**quad, "morphs": [{"positions": [0]}]}).encode()):
        path.write_bytes(data)
        result = run([pen, "check", str(game)], check=False)
        assert result.returncode == 1 and "format: quad.mesh.json: invalid mesh" in result.stderr, (data[:20], result)
    print("[PASS] PMSH v1/v2 vertex planes, LODs, skin, rig and damaged mesh rejection")


def check_instances(tmp, draw):
    game = Path(tmp) / "instances"
    prepare_mesh(game)
    header = frame(False)[:266]
    header[8] = header[235] = 0
    header[157:159] = [0, 0]
    packet = [*header, 0, 0, *IDENTITY, *([0]*6)]
    make_frames(game, packet, packet)
    path = game / "assets/quad.mesh.json"
    source = json.loads(path.read_text())
    quad = {k: source[k] for k in ("positions", "normals", "uvs", "indices")}
    shader = game / "assets/mesh.wgsl"
    shader.write_text("""
        struct V { @builtin(position) pos: vec4f, @location(0) color: vec3f };
        @vertex fn vertex(@location(0) p: vec3f) -> V { return V(vec4f(p,1), vec3f(0)); }
        @vertex /* separate the tokens */ fn
        vertex_persistent(@location(0) p: vec3f, @location(3) a: vec4f, @location(7) e: vec4f) -> V {
            return V(vec4f(p.x*0.25+a.x, p.y, p.z, 1), vec3f(a.y, e.w, 0.5));
        }
        @fragment fn fragment(v: V) -> @location(0) vec4f { return vec4f(v.color,1); }
    """)
    rng = random.Random(7)
    values = [[x, x/2+0.5] + [0]*17 + [rng.random()] for x in (-0.5, 0.5)]
    recipe = instance_recipe(quad)
    fixed = {**quad, "instances": {"data": [x*2 for record in values for x in record], "scale": 0.5,
                                    "min": [-1, -1, 0], "max": [1, 1, 1]}}
    expected = None
    for data in (packed_mesh(quad, True, values), pack_recipe(recipe),
                 json.dumps(fixed).encode(), json.dumps(recipe).encode()):
        path.write_bytes(data)
        draw(game, "--frames", "1", "--shot", str(game / "frame.png"))
        pixels = shot_pixels(game / "frame.png")
        for x, color in [(80, (64, 83, 128)), (240, (191, 38, 128)), (160, (0, 0, 0))]:
            i = (120*320+x)*4
            rgb = tuple(pixels[i:i+3])
            assert all(abs(a-b) <= 1 for a, b in zip(rgb, color)), (x, rgb, color)
        if expected is not None:
            assert pixels == expected
        expected = pixels
    # Put the second visible record in the final, partial batch. Only
    # offscreen instances occupy the intervening records.
    recipe["instances"]["recipe"]["inputs"][3:3] = [2, 0, 0] * 63
    recipe["instances"]["max"][0] = 2
    path.write_bytes(pack_recipe(recipe))
    draw(game, "--frames", "1", "--shot", str(game / "frame.png"))
    assert shot_pixels(game / "frame.png") == expected
    print("[PASS] persistent WGSL draws from fixed point, PMSH, JSON graph and compressed PMRP")


def check_baked_meshlets(tmp, run, pen):
    import tarfile
    game = Path(tmp) / "meshlets"
    prepare_mesh(game)
    n = 24
    positions, indices = [], []
    for y in range(n+1):
        for x in range(n+1):
            positions.extend([x/n-.5, y/n-.5, (x*y)/(n*n)])
            if x*y:
                z = y*(n+1)+x
                indices.extend([z-n-2, z-n-1, z, z, z-1, z-n-2])
    vertices = (n+1)**2
    quad = dict(positions=positions, normals=[0,0,1]*vertices, uvs=[0,0]*vertices, indices=indices, lods=[])
    path = game / "assets/quad.mesh.json"
    archive = Path(tmp) / "meshlets.tar"
    cache = Path(tmp) / "bake-cache"
    command = ["env", f"XDG_CACHE_HOME={cache}", pen, "build", "--game", str(game), "--out", str(archive)]

    def build():
        run(command)
        with tarfile.open(archive) as tar:
            return tar.extractfile("game/assets/quad.mesh.json").read()

    # Exercise the cold bake, a real hit, and rebuilding after silent damage.
    path.write_text(json.dumps(quad, indent=2))
    packed = build()
    entry, = (cache / "pen/meshlets").glob("packed-*/*")
    stamp = entry.stat().st_mtime_ns
    assert build() == packed and entry.stat().st_mtime_ns == stamp
    original = entry.read_bytes()
    damaged = bytearray(original)
    damaged[len(damaged)//2] ^= 1
    entry.write_bytes(damaged)
    assert build() == packed and entry.read_bytes() == original
    quad["positions"][0] += 0.125
    path.write_text(json.dumps(quad, indent=2))
    assert build() != packed
    quad["positions"][0] -= 0.125
    print("[PASS] mesh cache hit, damage recovery and source invalidation")
    assert packed[:4] == b"PMSH" and packed[5] == 130
    raw = zlib.decompress(packed[16:]) if packed[4] == 2 else packed
    at = 16+vertices*32+len(indices)*2
    mode, count, size = struct.unpack_from("<3I", raw, at)
    assert mode == 3 and count >= 2 and size == len(indices)
    at += 12

    def records(offset, stride, count):
        block = raw[offset:offset+stride*count]
        if packed[4] == 1:
            return [block[i:i+stride] for i in range(0,len(block),stride)]
        return [block[i::count] for i in range(count)]

    reordered = [int.from_bytes(b, "little") for b in records(at+64*count, 2, size)]
    triangles = []
    for record in records(at, 64, count):
        first, length, base, faces, unique = struct.unpack_from("<5I", record, 32)
        assert base == 0 and length == 3*faces and 0 < faces <= 124
        group = reordered[first:first+length]
        assert len(set(group)) == unique <= 64
        triangles.extend(tuple(group[i:i+3]) for i in range(0, length, 3))
    assert sorted(triangles) == sorted(tuple(indices[i:i+3]) for i in range(0, len(indices), 3))
    at += 64*count+2*size
    nodes, index_count, levels, leaves, roots = struct.unpack_from("<5I", raw, at)
    assert levels > 1 and nodes > leaves == count and roots > 0
    hierarchy = records(at+20, 112, nodes)
    assert at+20+112*nodes+index_count*2 == len(raw)
    for i, node in enumerate(hierarchy):
        parent = struct.unpack_from("<I", node, 100)[0]
        if parent == 0xffffffff:
            continue
        assert i < parent < nodes
        # Both sides of a replacement must switch at the same projected error.
        assert node[48:64] == hierarchy[parent][32:48]
        assert node[68:72] == hierarchy[parent][64:68]
    path.write_bytes(packed)
    run([pen, "check", str(game)])
    print("[PASS] packaged meshlets preserve all oriented triangles and respect cluster limits")

    # An explicit empty list suppresses automatic levels, even on a large
    # curved grid. Omitting it enables the packager's simplifier.
    del quad["lods"]
    path.write_text(json.dumps(quad))
    auto = Path(tmp) / "levels.tar"
    run([pen, "build", "--game", str(game), "--out", str(auto)])
    with tarfile.open(auto) as tar:
        packed = tar.extractfile("game/assets/quad.mesh.json").read()
    assert packed[5] == 138
    raw = zlib.decompress(packed[16:]) if packed[4] == 2 else packed
    at = 16+vertices*32+len(indices)*2
    levels = struct.unpack_from("<I", raw, at)[0]
    assert 1 <= levels <= 3
    previous, error = len(indices), 0
    for i in range(levels):
        size, bound = struct.unpack_from("<If", raw, at+4+i*8)
        assert 0 < size <= previous*.75 and size % 3 == 0
        assert error < bound <= .04
        previous, error = size, bound
    path.write_bytes(packed)
    run([pen, "check", str(game)])
    print("[PASS] automatic simplification, increasing detail errors and explicit opt-out")
