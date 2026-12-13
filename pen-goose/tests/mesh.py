"""Small independent mesh, material and field inputs for the GPU player."""
import json
from pathlib import Path
import subprocess

from images import VERTEX, png, shot_pixels
from services import packet

IDENTITY = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
MESH = """
struct Draw {
  model: mat4x4f, normal: mat4x4f, color: vec4f, settings: vec4f,
  parameters: vec4f, extra: array<vec4f, 32>, surface: array<vec4f, 5>,
  uv_transform: vec4f, maps: vec4f, tiles: vec4f,
};
@group(0) @binding(0) var<uniform> scene: array<vec4f, 43>;
@group(1) @binding(0) var<uniform> draw: Draw;
@group(1) @binding(3) var field: texture_2d<f32>;
@group(1) @binding(4) var layers: texture_2d<f32>;
@group(3) @binding(0) var<storage, read> bones: array<mat4x4f>;
@vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
  return draw.model * vec4f(p,1.0);
}
@vertex fn vertex_skinned(@location(0) p: vec3f, @location(9) j: vec4u, @location(10) w: vec4f)
    -> @builtin(position) vec4f {
  return draw.model * bones[j.x] * vec4f(p,1.0) * w.x;
}
@fragment fn fragment() -> @location(0) vec4f {
  if (draw.normal[0].x != 2.0 || draw.parameters.x != 0.75 || draw.extra[0].x != 16.0 ||
      draw.tiles.x != 9.0 || draw.settings.w != 5.0 || scene[42].x != 0.25) {
    return vec4f(0,0,0,1);
  }
  let red = textureLoad(field,vec2i(0,0),0).r + textureLoad(field,vec2i(1,0),0).r;
  let green = textureLoad(layers,vec2i(64,64),0).g;
  let blue = textureLoad(layers,vec2i(454,64),0).g;
  return vec4f(red,green,blue,1.0);
}
"""
FILTER = VERTEX + """
@group(0) @binding(4) var last: texture_2d<f32>;
@fragment fn fragment(c: Corner) -> @location(0) vec4f {
  return textureLoad(last,vec2i(c.position.xy),0).gbra;
}
"""


def frame(second):
    header = [4670534, 1] + [0] * 264
    header[3] = 1
    header[8] = 2
    header[20:52] = 2 * IDENTITY
    header[67] = 4
    header[157:159] = [1, 8]
    header[198] = header[200] = 1
    header[205:211] = [1] * 6
    header[235] = 1
    model = IDENTITY.copy()
    model[0] = 0.5
    draw = [0, 0, *model, 4, 0.75, 0, 0, 0, 1]
    filters = 2 * [0, 0, 80, 240, 0, 0, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0]
    patch = [0, 2, 1, int(second), 0, 1, 1, 0.5 if second else 0.25]
    bone = IDENTITY.copy()
    bone[12] = -1
    style = [5260632, 1, 65011, 1, 0.25]
    return [*header, *draw, *filters, *patch, 0, 0, 0, *bone, 16, 0, 0, 0, *style]


def make_frames(game, first, second):
    # The validation frame is empty. The next two calls each send a
    # different packet. The host can skip rendering the first real frame.
    src = Path(__file__).with_name("services.wat").read_text()
    src = src.replace("FINISH", "i32.const 0")
    src = src.replace("SECOND_LIVE_FRAME", "(local.set $reply (i32.const 8192))")
    src = src.replace("HANDSHAKE", packet([4670544, 2, 1, 0]))
    src = src.replace("STARTUP", packet([2, 4670534, 1] + [0] * 264))
    src = src.replace("FRAME", packet([2, *first]))
    src = src.rstrip()[:-1] + f'\n  (data (i32.const 8192) "{packet([2, *second])}"))\n'
    wat = game / "mesh.wat"
    wasm = game / "game.wasm"
    wat.write_text(src)
    subprocess.run(["wat2wasm", wat, "-o", wasm], check=True)
    with wasm.open("ab") as out:
        out.write(b"\0\x0d\x09squid:abi\x08\0\0")
        out.write(b"\0\x12\x10squid:invocation\x01")


def prepare_mesh(game):
    assets = game / "assets"
    assets.mkdir(parents=True)
    (game / "game.json").write_text('{"name":"mesh","title":"Mesh"}')
    (assets / "catalog.json").write_text(json.dumps({
        "meshes": ["quad.mesh.json"],
        "materials": ["mesh.material.json", "filter.material.json"], "sounds": [],
    }))
    (assets / "mesh.wgsl").write_text(MESH)
    (assets / "filter.wgsl").write_text(FILTER)
    (assets / "quad.mesh.json").write_text(json.dumps({
        "positions": [-1, -1, 0.5, 1, -1, 0.5, 1, 1, 0.5, -1, 1, 0.5],
        "normals": [0, 0, 1] * 4, "indices": [0, 1, 2, 2, 3, 0],
        "joints": [0] * 16, "weights": [1, 0, 0, 0] * 4,
    }))
    (assets / "mesh.material.json").write_text(json.dumps({
        "shader": "mesh.wgsl", "ormTexture": "orm.png",
        "surface": {"clearcoatRoughnessTexture": "rough.png"},
    }))
    (assets / "filter.material.json").write_text(json.dumps({
        "shader": "filter.wgsl", "scene_filter": True,
    }))
    for name, value in (("orm", 100), ("rough", 181)):
        (assets / f"{name}.png").write_bytes(png(1, 1, 8, 6, bytes([0, 30, value, 50, 255])))
    make_frames(game, frame(False), frame(True))


def check_mesh(tmp, run):
    game = tmp / "mesh"
    prepare_mesh(game)
    run(game, "--script", "shot=a shot=b", "--shots", str(game))
    run(game, "--frames", "2", "--shot", str(game / "late.png"))
    for name, red in [("a", 64), ("b", 191), ("late", 191)]:
        data = shot_pixels(game / f"{name}.png")
        for x, expected in [(40, (181, red, 100)), (120, (red, 100, 181)), (240, (0, 0, 0))]:
            i = (120*320+x)*4
            rgb = tuple(data[i:i+3])
            assert rgb == expected, (name, x, rgb, expected)
    # An out-of-bounds patch must reject the entire second frame without
    # corrupting the previously published picture.
    bad = frame(True)
    bad[266 + 24 + 34 + 3] = 2
    make_frames(game, frame(False), bad)
    result = run(game, "--frames", "2", "--shot", str(game / "rejected.png"))
    assert "rejected=1" in result.stdout, result
    assert shot_pixels(game / "rejected.png") == shot_pixels(game / "a.png")
    print("[PASS] mesh, skinning, uniforms, compute atlas, field history and stacked scene filters")
