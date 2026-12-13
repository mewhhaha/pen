"""Small independent pixel fixtures for the AOT and WebGPU players."""
import base64
import json
from pathlib import Path
import shutil
import struct
import zlib


def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))


def png(width, height, bits, color, rows, extra=b"", interlace=0):
    header = struct.pack(">IIBBBBB", width, height, bits, color, 0, 0, interlace)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + extra +
            chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def gtex(channels, kind, width, height, levels):
    data = struct.pack("<4s4BII", b"GTEX", 2, channels, kind, len(levels), width, height)
    for level in levels:
        compressed = zlib.compress(level)
        data += struct.pack("<I", len(compressed)) + compressed
    return data


def ktx2(width, height, levels, compress, vk=43):
    ident = b"\xabKTX 20\xbb\r\n\x1a\n"
    header = struct.pack("<12s9I4I2Q", ident, vk, 1, width, height, 0, 0, 1,
                         len(levels), 3 if compress else 0, 0, 0, 0, 0, 0, 0)
    # Index level zero first while storing bytes smallest mip first.
    entries, data = [], b""
    for level in reversed(levels):
        stored = zlib.compress(level) if compress else level
        entries.append(struct.pack("<3Q", 80+24*len(levels)+len(data), len(stored), len(level)))
        data += stored
    return header + b"".join(reversed(entries)) + data


# Two pixels, red and green, encoded as a 4:4:4 progressive JPEG.
# The decoded RGB values in Rust Pen are (254, 0, 0) and (0, 255, 1).
JPEG = base64.b64decode("""
/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB
AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/2wBDAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB
AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/wgARCAABAAIDAREAAhEBAxEB/8QAFAABAAAAAAAAAAAAAAAAAAAA
Bv/EABQBAQAAAAAAAAAAAAAAAAAAAAn/2gAMAwEAAhADEAAAAWZhmR//xAAVEAEBAAAAAAAAAAAAAAAAAAAFNf/a
AAgBAQABBQIaP//EABoRAAEFAQAAAAAAAAAAAAAAAAgABgc4d7b/2gAIAQMBAT8BKKzJE7rLnfuBf//EABkRAAEF
AAAAAAAAAAAAAAAAAAUAAzV1tP/aAAgBAgEBPwE5NmLQhrdX/8QAGRAAAQUAAAAAAAAAAAAAAAAAAAMEBXW0/9oA
CAEBAAY/AoqtY5Uj/8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPyFc/9oADAMBAAIAAwAAABBf/8QAFBEB
AAAAAAAAAAAAAAAAAAAAAP/aAAgBAwEBPxBT/8QAFBEBAAAAAAAAAAAAAAAAAAAAAP/aAAgBAgEBPxBJ/8QAFBAB
AAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPxBx/9k=
""")


def recipe(nodes, image=JPEG, width=2, height=1):
    graph = json.dumps(dict(nodes=nodes)).encode()
    return (struct.pack("<4s4BIII", b"GTEX", 3, 4, 1, max(width, height).bit_length(),
                        width, height, len(graph)) + graph + image)


def shot_pixels(path):
    # The Goose encoder emits a single IDAT and no row prediction.
    data = path.read_bytes()
    width, height = struct.unpack_from(">II", data, 16)
    pos = data.index(b"IDAT")
    size, = struct.unpack_from(">I", data, pos-4)
    raw = zlib.decompress(data[pos+4:pos+4+size])
    stride = width*4+1
    assert len(raw) == stride*height and not any(raw[::stride])
    return b"".join(raw[y*stride+1:(y+1)*stride] for y in range(height))


VERTEX = """
struct Sprite { rect: vec4f, uv: vec4f, color: vec4f, parameters: vec4f };
@group(0) @binding(0) var<uniform> screen: vec4f;
@group(0) @binding(1) var<storage, read> sprites: array<Sprite>;
@group(0) @binding(2) var image: texture_2d<f32>;
@group(0) @binding(3) var smp: sampler;
struct Corner {
  @builtin(position) position: vec4f,
  @location(0) uv: vec2f,
  @location(1) color: vec4f,
};
@vertex fn vertex(@builtin(vertex_index) v: u32, @builtin(instance_index) index: u32) -> Corner {
  let s = sprites[index];
  let p = array<vec2f,6>(vec2f(0,0),vec2f(1,0),vec2f(0,1),vec2f(0,1),vec2f(1,0),vec2f(1,1))[v];
  let xy = (s.rect.xy + s.rect.zw*p) / screen.xy;
  return Corner(vec4f(xy*vec2f(2,-2)+vec2f(-1,1),0,1), mix(s.uv.xy,s.uv.zw,p), s.color);
}
"""
IMAGE = VERTEX + """
@fragment fn fragment(c: Corner) -> @location(0) vec4f {
  return textureSampleLevel(image,smp,c.uv,0.0) * c.color;
}
"""
DISTANCE = VERTEX + """
@fragment fn fragment(c: Corner) -> @location(0) vec4f {
  let d = textureSampleLevel(image,smp,c.uv,0.0).r;
  let edge = max(fwidth(d)*0.7,0.001);
  return vec4f(c.color.rgb,c.color.a*smoothstep(0.5-edge,0.5+edge,d));
}
"""


def check_images(tmp, bundle, command, *, gpu=False, compression=False):
    game = Path(tmp) / "textures"
    shutil.copytree(bundle, game)
    assets = game / "assets"
    shot = game / "out.png"

    def render(texture, shader=IMAGE, name=None):
        if name is None:
            name = "image.gtex" if texture.startswith(b"GTEX") else "image.png"
        (assets / name).write_bytes(texture)
        (assets / "fill.wgsl").write_text(shader)
        (assets / "fill.material.json").write_text(json.dumps({
            "shader": "fill.wgsl", "texture": name, "lighting": "unlit", "color": [1, 1, 1, 1],
        }))
        command(game, shot)
        pixels = shot_pixels(shot)
        # Sample across the field, clear of the moving gems and the player.
        return [tuple(pixels[(22*320+x)*4:(22*320+x)*4+4]) for x in (4, 66, 253)]

    clear, fill = (10, 13, 20, 255), (28, 36, 51, 255)
    assert render(gtex(1, 0, 2, 1, [b"\x00\xff"]), DISTANCE) == [clear, clear, fill]
    rgba = bytes([255, 0, 0, 255, 0, 255, 0, 255])
    colors = [clear, (28, 0, 0, 255), (0, 36, 0, 255)]
    assert render(gtex(4, 1, 2, 1, [bytes(4), rgba])) == colors
    assert render(JPEG, name="image.jpg") == colors
    assert render(JPEG[:-20], name="image.jpg") == [clear, fill, fill]
    # Generate an opaque alpha channel and join it with the original RGB.
    graph = [dict(op="source"), dict(op="luma", input=0, weights=[0.3, 0.6, 0.1]),
             dict(op="scale", input=1, scale=[0], offset=[1], clamp=True),
             dict(op="join", a=0, b=2)]
    assert render(recipe(graph)) == colors
    assert render(recipe(graph[:-1])) == [clear, fill, fill]
    assert render(recipe(graph + [dict(op="abs", input=4)])) == [clear, fill, fill]
    if gpu:
        # A plain image gets a GPU-built mip chain. The GTEX path uses
        # the supplied levels even if they differ from that downsample.
        small = IMAGE.replace("c.uv,0.0", "c.uv,1.0")
        mixed = [clear, (14, 18, 0, 255), (14, 18, 0, 255)]
        assert render(png(2, 1, 8, 6, b"\x00" + rgba), small) == mixed
        assert render(recipe(graph), small) == mixed
        assert render(gtex(4, 1, 2, 1, [bytes(4), rgba]), small) == [clear, clear, clear]
    for compress in (False, True):
        tree = ktx2(2, 1, [rgba, bytes(4)], compress)
        assert render(tree, name="image.ktx2") == colors
        assert render(tree[:-1], name="image.ktx2") == [clear, fill, fill]
    (assets / "image.rgba.ktx2").write_bytes(tree)
    assert render(b"", name="image.ktx2") == colors
    # Solid red in BC7 mode 6, ASTC void-extent and ETC2 individual mode.
    # A 2x2 mip must still upload a whole block. The ordinary fallback
    # is green and remains available to the software renderer.
    red = (1 << 6) | (0x3fff << 7) | (0x3fff << 49) | (3 << 63)
    for family, vk, tile in [
        ("bc7", 146, red.to_bytes(16, "little")),
        ("astc", 158, bytes.fromhex("fcfdffffffffffffffff00000000ffff")),
        ("etc2", 152, bytes.fromhex("ff00000000000000ff00000000000000")),
    ]:
        (assets / f"blocks.{family}.ktx2").write_bytes(ktx2(4, 4, [tile, tile], True, vk))
    green = b"\0\xff\0\xff"*16
    expected = colors[1] if compression else colors[2]
    assert render(ktx2(4, 4, [green], False), name="blocks.ktx2") == [clear, expected, expected]
    assert render(png(2, 1, 8, 6, b"\x00" + rgba)) == colors
    # In Adam7, a 2x1 image has only two non-empty passes. The Up
    # prediction must see a fresh row at the start of the second pass.
    passes = b"\x02" + rgba[:4] + b"\x02" + rgba[4:]
    assert render(png(2, 1, 8, 6, passes, interlace=1)) == colors
    assert render(png(2, 1, 1, 3, b"\x00\x40", chunk(b"PLTE", b"\xff\0\0\0\xff\0"))) == colors
    assert render(png(2, 1, 8, 0, b"\x00\x80\xff")) == [clear, (6, 8, 11, 255), fill]
    # A bad last level must never publish the partially decoded mip chain.
    truncated = gtex(4, 1, 2, 1, [bytes(4), rgba])[:-1]
    assert render(truncated) == [clear, fill, fill]
    print("[PASS] display color, PNG, progressive JPEG, KTX2 variants, GTEX levels and recipes, signed distance and incomplete textures")
