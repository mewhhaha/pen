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
    src = f"""(module
      (import "pen:guest/1" "exchange" (func $exchange (param i32) (result i32)))
      (memory (export "memory") 2)
      (func (export "pen:allocate") (param i32) (result i32) i32.const 32768)
      (data (i32.const 4) "{packet([4670544, 2, 1, 0])}")
      (data (i32.const 64) "{packet([2, *first])}")
      (data (i32.const 8192) "{packet([2, *second])}")
      (data (i32.const 16384) "{packet([2, 4670534, 1] + [0] * 264)}")
      (func (export "pen:main")
        (local $reply i32) (local $op f32) (local $frames i32)
        (local.set $reply (i32.const 4))
        (loop $next
          (local.set $op (f32.load offset=8 (call $exchange (local.get $reply))))
          (if (f32.eq (local.get $op) (f32.const 0)) (then return))
          (i32.store (i32.const 32) (i32.const 1))
          (f32.store (i32.const 36) (local.get $op))
          (local.set $reply (i32.const 32))
          (if (f32.eq (local.get $op) (f32.const 2)) (then
            (local.set $reply (select (i32.const 8192) (i32.const 64)
              (i32.gt_u (local.get $frames) (i32.const 1))))
            (if (i32.eqz (local.get $frames)) (then (local.set $reply (i32.const 16384))))
            (local.set $frames (i32.add (local.get $frames) (i32.const 1)))))
          br $next)))"""
    wat = game / "mesh.wat"
    wasm = game / "game.wasm"
    wat.write_text(src)
    subprocess.run(["wat2wasm", wat, "-o", wasm], check=True)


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


def check_depth_and_insets(tmp, run):
    game = tmp / "maps"
    prepare_mesh(game)
    assets = game / "assets"
    (assets / "mesh.wgsl").write_text("""
        @group(0) @binding(0) var<uniform> camera: array<vec4f,43>;
        @group(0) @binding(1) var far_map: texture_depth_2d;
        @group(0) @binding(3) var sun: texture_depth_2d_array;
        @group(2) @binding(4) var local_maps: texture_depth_2d_array;
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
          return mat4x4f(camera[4],camera[5],camera[6],camera[7]) *
                 mat4x4f(camera[0],camera[1],camera[2],camera[3]) * vec4f(p,1.0);
        }
        @fragment fn fragment() -> @location(0) vec4f {
          if (camera[20].x == 0.0) { return vec4f(camera[8].rgb,1); }
          let near = textureLoad(sun,vec2i(16),0,0);
          let far = textureLoad(far_map,vec2i(16),0);
          let spot = textureLoad(local_maps,vec2i(16),0,0);
          return vec4f(near,far,select(0.0,0.75,spot > 0.9 && spot < 1.0),1.0);
        }
    """)
    one = frame(False)[:266]
    one[8:11] = [1, 1, 1]
    one[128:144] = IDENTITY
    one[144] = 32
    one[149:151] = [1, 32]
    one[157:159] = [0, 0]
    one[168:170] = [1, 2]
    one[235] = 0
    draw = [0, 0, *IDENTITY, 0, 0, 0, 0, 0, 0]
    # The scene-filter sprite samples the depth results before composition.
    sprite = [0, 0, 80, 240, 0, 0, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0]
    inset = [16, 32, 96, 96, *IDENTITY, *IDENTITY, 0.125, 0.375, 0.625, *([0]*6), 1, 0, 0]
    light = [0, 0, 1.5, 4, 1, 1, 1, 0, 0, -1, 0.8, 0.6, 1, 7]
    far = IDENTITY.copy()
    far[10] = 0.5
    cascades = [*IDENTITY, 0.1, 2, *far, 0.2, 5]
    first = [*one, *draw, *sprite, *inset, *draw, *light, *cascades]
    inset[0], inset[2], inset[-2] = 175, 56, 4
    second = [*one, *draw, *sprite, *inset, *draw, *light, *cascades]
    make_frames(game, first, second)
    run(game, "--script", "shot=a shot=b", "--shots", str(game))
    for name, icon in [("a", 48), ("b", 200)]:
        data = shot_pixels(game / f"{name}.png")
        for x, expected in [(icon, (32, 96, 159)), (135, (128, 64, 191)), (8, (64, 191, 128))]:
            i = (64*320+x)*4
            rgb = tuple(data[i:i+3])
            assert all(abs(a-b) <= 1 for a, b in zip(rgb, expected)), (name, x, rgb, expected)
    print("[PASS] sun and spot depth maps, farthest cascade, independent smooth and pixelated insets")


def check_transmission(tmp, run):
    game = tmp / "water"
    prepare_mesh(game)
    assets = game / "assets"
    (assets / "catalog.json").write_text(json.dumps({
        "meshes": ["quad.mesh.json"],
        "materials": ["stone.json", "water.json"], "sounds": [],
    }))
    (assets / "stone.json").write_text('{"shader":"stone.wgsl"}')
    (assets / "water.json").write_text('{"shader":"water.wgsl", "blend":true}')
    vertex = """
        @group(1) @binding(0) var<uniform> model: mat4x4f;
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
          return model * vec4f(p, 1.0);
        }
    """
    (assets / "stone.wgsl").write_text(vertex + """
        @fragment fn fragment() -> @location(0) vec4f { return vec4f(0.25, 0.75, 0.0, 1.0); }
    """)
    (assets / "water.wgsl").write_text(vertex + """
        @group(0) @binding(14) var background: texture_2d<f32>;
        @group(0) @binding(15) var nearest: texture_2d<f32>;
        @fragment fn fragment(@builtin(position) p: vec4f) -> @location(0) vec4f {
          let diffused = textureLoad(background, vec2i(p.xy)/8, 3).g;
          let depth = textureLoad(nearest, vec2i(p.xy), 0).r;
          return vec4f(diffused, depth, 1.0, 0.5);
        }
    """)
    header = frame(False)[:266]
    header[3], header[8], header[235] = 2, 0, 0
    header[157:159] = [0, 0]
    water = IDENTITY.copy()
    water[0], water[14] = 0.5, -0.25
    draws = [0, 1, *water, *([0]*6), 0, 0, *IDENTITY, *([0]*6)]
    for samples in (1, 4):
        header[67] = samples
        first = [*header, *draws]
        # Ambient occlusion on a flat surface leaves this patch unchanged.
        first[71] = 1
        make_frames(game, first, [*header, *draws])
        run(game, "--script", "shot=a shot=b", "--shots", str(game))
        for name in ("a", "b"):
            data = shot_pixels(game / f"{name}.png")
            for x, expected in [(40, (64, 191, 0)), (160, (128, 159, 128))]:
                i = (120*320+x)*4
                rgb = tuple(data[i:i+3])
                assert all(abs(a-b) <= 1 for a, b in zip(rgb, expected)), (name, samples, x, rgb, expected)
    print("[PASS] translucent materials sample nearest depth and opaque color mips at 1× and 4× MSAA")
