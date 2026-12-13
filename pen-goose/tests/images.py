"""Small independent pixel fixtures for the AOT and WebGPU players."""
import json
from pathlib import Path
import shutil
import struct
import zlib


def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))


def png(width, height, bits, color, rows, extra=b""):
    header = struct.pack(">IIBBBBB", width, height, bits, color, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + extra +
            chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def gtex(channels, kind, width, height, levels):
    data = struct.pack("<4s4BII", b"GTEX", 2, channels, kind, len(levels), width, height)
    for level in levels:
        compressed = zlib.compress(level)
        data += struct.pack("<I", len(compressed)) + compressed
    return data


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


def check_images(tmp, bundle, command):
    game = Path(tmp) / "textures"
    shutil.copytree(bundle, game)
    assets = game / "assets"
    shot = game / "out.png"

    def render(texture, shader=IMAGE):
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
    assert render(png(2, 1, 8, 6, b"\x00" + rgba)) == colors
    assert render(png(2, 1, 1, 3, b"\x00\x40", chunk(b"PLTE", b"\xff\0\0\0\xff\0"))) == colors
    assert render(png(2, 1, 8, 0, b"\x00\x80\xff")) == [clear, (6, 8, 11, 255), fill]
    # A bad last level must never publish the partially decoded mip chain.
    truncated = gtex(4, 1, 2, 1, [bytes(4), rgba])[:-1]
    assert render(truncated) == [clear, fill, fill]
    print("[PASS] display color, PNG formats, GTEX levels, signed distance and incomplete textures")
