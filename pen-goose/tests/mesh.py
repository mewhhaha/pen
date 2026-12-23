"""Small independent mesh, material and field inputs for the GPU player."""
import json
import math
import struct
from pathlib import Path
import subprocess

from images import VERTEX, png, shot_pixels
from services import development_steps, frame_header, packet

IDENTITY = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]


def lit_material(shader="mesh.wgsl", **fields):
    return json.dumps({"shader": shader, "color": [.8, .8, .8, 1], "lighting": "lit", **fields})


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
    header = frame_header()
    header[3] = 1
    header[8] = 2
    header[20:52] = 2 * IDENTITY
    header[67] = 4
    header[69] = 1  # Full resolution for tests of scene geometry.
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


def make_frames(game, first, second, third=None, *, startup=None, save_clock=False, third_after=2):
    # The validation frame defaults to empty. The next two calls each send a
    # different packet. The host can skip rendering the first real frame.
    startup = frame_header() if startup is None else startup
    # Large lighting packets must not overwrite neighbouring replies or input.
    largest = max(map(len, (first, second, startup, third or ())))
    stride = max(8192, 4 * (largest + 2) + 64)
    base = stride * 4
    clock = f"""
          (if (f32.eq (local.get $op) (f32.const 3)) (then
            (i32.store (i32.const 32) (i32.const 2))
            (f32.store (i32.const 40) (f32.convert_i32_u (local.get $frames)))))
          (if (f32.eq (local.get $op) (f32.const 4)) (then
            (local.set $frames (i32.trunc_f32_u (f32.load (i32.const {base + 12}))))))
    """ if save_clock else ""
    third_data = ""
    if third is not None:
        third_data = f'(data (i32.const {3 * stride}) "{packet([2, *third])}")'
    src = f"""(module
      (import "pen:guest/1" "exchange" (func $exchange (param i32) (result i32)))
      (memory (export "memory") {1 + (base + 65535) // 65536})
      (func (export "pen:allocate") (param i32) (result i32) i32.const {base})
      (data (i32.const 4) "{packet([4670544, 2, 1, 0])}")
      (data (i32.const 64) "{packet([2, *first])}")
      (data (i32.const {stride}) "{packet([2, *second])}")
      (data (i32.const {2 * stride}) "{packet([2, *startup])}")
      {third_data}
      (func (export "pen:main")
        (local $reply i32) (local $op f32) (local $frames i32)
        (local.set $reply (i32.const 4))
        (loop $next
          (local.set $op (f32.load offset=8 (call $exchange (local.get $reply))))
          (if (f32.eq (local.get $op) (f32.const 0)) (then return))
          (i32.store (i32.const 32) (i32.const 1))
          (f32.store (i32.const 36) (local.get $op))
          (local.set $reply (i32.const 32))
          {clock}
          (if (f32.eq (local.get $op) (f32.const 2)) (then
            (local.set $reply (select (i32.const {stride}) (i32.const 64)
              (i32.gt_u (local.get $frames) (i32.const 1))))
            (if (i32.eqz (local.get $frames)) (then (local.set $reply (i32.const {2 * stride}))))
            (if (i32.gt_u (local.get $frames) (i32.const {third_after}))
                (then (local.set $reply (i32.const {3 * stride if third is not None else stride}))))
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
        "uvs": [0, 0, 1, 0, 1, 1, 0, 1],
        "skeleton": [{"name": "root", "translation": [0]*3, "rotation": [0, 0, 0, 1], "scale": [1]*3}],
        "skin": [{"node": 0, "inverseBind": IDENTITY}],
        "joints": [0] * 16, "weights": [1, 0, 0, 0] * 4,
    }))
    (assets / "mesh.material.json").write_text(json.dumps({
        "shader": "mesh.wgsl", "ormTexture": "orm.png",
        "color": [1, 1, 1, 1], "lighting": "lit",
        "surface": {"clearcoatRoughnessTexture": "rough.png"},
    }))
    (assets / "filter.material.json").write_text(json.dumps({
        "shader": "filter.wgsl", "scene_filter": True,
        "color": [1, 1, 1, 1], "lighting": "unlit",
    }))
    for name, value in (("orm", 100), ("rough", 181)):
        (assets / f"{name}.png").write_bytes(png(1, 1, 8, 6, bytes([0, 30, value, 50, 255])))
    make_frames(game, frame(False), frame(True))


def large_mesh_textures(game):
    # A single level larger than the GPU upload batch must be split by
    # row. Both chunks are needed when the mesh shader samples this map.
    width, height = 1536, 1536
    row = bytes([0]) + bytes([30, 100, 50, 255]) * width
    (game / "assets/orm.png").write_bytes(png(width, height, 8, 6, row * height))
    (game / "assets/mesh.wgsl").write_text(MESH.replace(
        "textureLoad(layers,vec2i(64,64),0).g",
        "0.5 * (textureLoad(layers,vec2i(64,64),0).g + textureLoad(layers,vec2i(64,124),0).g)"))


def check_sparse_mesh(pen, tmp):
    # Reindex a quad so two corners in each triangle have identical low
    # 16 bits. The triangles must survive eviction within a single draw.
    game = tmp / "sparse-quad"
    prepare_mesh(game)
    header = frame_header()
    header[3] = 1
    header[20:52] = 2 * IDENTITY
    image = [*header, 0, 0, *IDENTITY, 0, 0, 0, 0, 0, 0]
    make_frames(game, image, image)
    path = game / "assets/quad.mesh.json"
    quad = json.loads(path.read_text())
    for name, ids in [("dense", [0, 1, 2, 3]), ("sparse", [0, 1, 65536, 65537])]:
        data = {"indices": [ids[i] for i in quad["indices"]]}
        for key, stride in [("positions", 3), ("normals", 3), ("uvs", 2)]:
            padding = quad[key][:stride] * (ids[2]-2)
            data[key] = quad[key][:2*stride] + padding + quad[key][2*stride:]
        path.write_text(json.dumps(data))
        subprocess.run([pen, "run", game, "--headless", "--frames", "1", "--size", "320x240",
                        "--shot", game / f"{name}.png"], check=True)
    pixels = shot_pixels(game / "dense.png")
    assert all(pixels[::4]), "expected the quad to cover the viewport"
    assert shot_pixels(game / "sparse.png") == pixels
    print("[PASS] software rendering of sparse and densely indexed quads")


def filtering_fixture(game):
    prepare_mesh(game)
    assets = game / "assets"
    # One red texel, three green. Level one is predominantly green.
    red, green = bytes([255, 0, 0, 255]), bytes([0, 255, 0, 255])
    (assets / "colors.png").write_bytes(png(2, 2, 8, 6, b"\0" + red + green + b"\0" + green * 2))
    (assets / "mesh.material.json").write_text(lit_material(texture="colors.png"))
    (assets / "mesh.wgsl").write_text(MESH.split("@fragment")[0] + """
@group(1) @binding(1) var colors: texture_2d<f32>;
@group(1) @binding(2) var filtering: sampler;
@fragment fn fragment() -> @location(0) vec4f {
  return textureSampleLevel(colors, filtering, vec2f(0.25), 1.0);
}
""")
    header = frame_header()
    header[3] = 1
    header[20:52] = 2 * IDENTITY
    finest = [*header, 0, 0, *IDENTITY, 0, 0, 0, 0, 0, 0]
    filtered = finest.copy()
    filtered[70] = 1
    make_frames(game, finest, filtered, finest)


def check_filtering(tmp, run):
    game = tmp / "filtering"
    filtering_fixture(game)
    run(game, "--script", "shot=a shot=b shot=c", "--shots", str(game))
    colors = [tuple(shot_pixels(game / f"{name}.png")[(120*320+160)*4:][:3]) for name in "abc"]
    a, b, c = colors
    assert a == c and a[0] > a[1] and b[0] < b[1], colors
    print("[PASS] mesh filtering switches between level zero and mipmapped sampling during play")


def material_views_fixture(game):
    prepare_mesh(game)
    assets = game / "assets"
    # This one sRGB image is both an unmodified color map and a normal map.
    # One white texel gives 0.25 in linear light and stores 137/255 in sRGB.
    # At 0.5 Mesa and SwiftShader can round the mip to different bytes.
    black = bytes([0, 0, 0, 255])
    white = bytes([255, 255, 255, 255])
    rows = b"\0" + black + white + b"\0" + black * 2
    (assets / "split.png").write_bytes(png(2, 2, 8, 6, rows))
    names = ["opaque.json", "no-shadow.json", "unlit.json"]
    for name in names:
        (assets / name).write_text(json.dumps({
            "shader": "mesh.wgsl", "color": [1, 1, 1, 1], "lighting": "unlit" if name == names[2] else "lit",
            "shadow": name != names[1], "texture": "split.png",
            "normalTexture": "split.png", "ormTexture": "split.png",
        }))
    (assets / "catalog.json").write_text(json.dumps({
        "meshes": ["quad.mesh.json"], "materials": names, "sounds": [],
    }))
    (assets / "mesh.wgsl").write_text("""
        @group(0) @binding(9) var contact: texture_depth_2d;
        @group(1) @binding(1) var base: texture_2d<f32>;
        @group(1) @binding(3) var normal: texture_2d<f32>;
        @group(1) @binding(4) var orm: texture_2d<f32>;
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
          return vec4f(p, 1.0);
        }
        @fragment fn fragment(@builtin(position) p: vec4f) -> @location(0) vec4f {
          if (p.x > 160.0) {
            // The quad is at 0.5 and the cleared map is at 1.0.
            // Avoid a half-byte rounding tie on different GPU backends.
            let blocked = textureLoad(contact,vec2i(16),0) < 0.75;
            return vec4f(select(0.75,0.25,blocked),0.,0.,1.);
          }
          return vec4f(textureLoad(base,vec2i(0),1).r, textureLoad(normal,vec2i(0),1).r,
                       textureLoad(orm,vec2i(0),1).r, 1.);
        }
    """)
    header = frame_header()
    header[3] = header[69] = 1
    header[20:36] = header[128:144] = IDENTITY
    header[36:52] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, -1.01, -1, 0, 0, -0.101, 0]
    header[144], header[147], header[148], header[169] = 32, 8, 0.5, 1
    model = IDENTITY.copy()
    model[14] = -1.5
    make_frames(game, *([*header, 0, i, *model, 0, 0, 0, 0, 0, 0, *IDENTITY, 0.1, 4] for i in range(3)))


def check_material_views(tmp, run):
    game = tmp / "material-views"
    material_views_fixture(game)
    run(game, "--script", "shot=a shot=b shot=c", "--shots", str(game))
    for name in "abc":
        pixels = shot_pixels(game / f"{name}.png")
        left = tuple(pixels[(120*320+80)*4:][:3])
        right = pixels[(120*320+240)*4]
        assert all(abs(a-b) <= 2 for a, b in zip(left, (64, 137, 64))), (name, left)
        # Only the lit, shadow-casting quad should occlude the contact map.
        assert right == (64 if name == "a" else 191), (name, right)
    print("[PASS] shared color and normal mips, standalone ORM, and contact shadow eligibility")


def check_mesh(tmp, run):
    game = tmp / "mesh"
    prepare_mesh(game)
    large_mesh_textures(game)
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
    result = run(*development_steps(game, 2), "--shot", str(game / "rejected.png"))
    assert "rejected=1" in result.stdout, result
    assert shot_pixels(game / "rejected.png") == shot_pixels(game / "a.png")
    print("[PASS] mesh, skinning, uniforms, compute atlas, field history and stacked scene filters")

    # All three pictures reuse the same material and transform. An extra
    # vector disappears, then only the parameter value changes.
    game = tmp / "row-updates"
    picture = scale_fixture(game)
    (game / "assets/mesh.wgsl").write_text(MESH.split("@fragment")[0] + """
        @fragment fn fragment() -> @location(0) vec4f {
          return vec4f(draw.parameters.x,draw.extra[0].x,0.0,1.0);
        }
    """)
    a = picture(1, 1, 0)
    a[-6:] = [4, 1, 0, 0, 0, 1, 1, 0, 0, 0]
    b = a[:-4]
    b[-1] = 0
    c = b.copy()
    c[-5] = 0
    make_frames(game, a, b, c)
    run(game, "--script", "shot=a shot=b shot=c", "--shots", game)
    center = (120*320+160)*4
    red, green = shot_pixels(game / "a.png")[center:center+2]
    assert red == green and red > 200
    assert tuple(shot_pixels(game / "b.png")[center:center+2]) == (red, 0)
    assert tuple(shot_pixels(game / "c.png")[center:center+2]) == (0, 0)
    print("[PASS] shortened extras and a parameter-only edit on a reused uniform row")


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
    (assets / "stone.json").write_text(lit_material("stone.wgsl"))
    (assets / "water.json").write_text(lit_material("water.wgsl", blend=True))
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


def check_post(tmp, run):
    game = tmp / "post"
    prepare_mesh(game)
    assets = game / "assets"
    (assets / "catalog.json").write_text(json.dumps({
        "meshes": ["quad.mesh.json"],
        "materials": ["plain.json", "marked.json"], "sounds": [],
    }))
    (assets / "plain.json").write_text(lit_material())
    (assets / "marked.json").write_text(lit_material(aberration=True))
    (assets / "mesh.wgsl").write_text("""
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
          return vec4f(p.x * 0.5, p.y, p.z, 1.0);
        }
        @fragment fn fragment() -> @location(0) vec4f {
          return vec4f(0.75, 0.5, 0.25, 1.0);
        }
    """)
    header = frame(False)[:266]
    header[8], header[235] = 0, 0
    header[157:159] = [0, 0]
    header[65], header[73] = 0.05, 1
    draw = [0, 0, *IDENTITY, *([0]*6)]
    for samples in (1, 4):
        header[67] = samples
        first = [*header, *draw]
        second = first.copy()
        second[267] = 1
        make_frames(game, first, second)
        run(game, "--script", "shot=a shot=b", "--shots", str(game))
        for shot, left, right in [("a", (0, 0, 0), (0, 0, 0)), ("b", (0, 0, 64), (191, 0, 0))]:
            data = shot_pixels(game / f"{shot}.png")
            for x, expected in [(60, (0, 0, 0)), (74, left), (160, (191, 128, 64)), (246, right)]:
                i = (120*320+x)*4
                rgb = tuple(data[i:i+3])
                assert all(abs(a-b) <= 1 for a, b in zip(rgb, expected)), (samples, shot, x, rgb, expected)
    # A stable interior, a blurred halo and time-varying film grain.
    header[65], header[68], header[152] = 0, 1, 1
    first = [*header, *draw]
    second = first.copy()
    second[253:257] = [0.2, 0.3, 0.1, 0.5]
    make_frames(game, first, second)
    run(game, "--script", "shot=a shot=b shot=c", "--shots", str(game))
    a, b, c = [shot_pixels(game / f"{name}.png") for name in "abc"]
    assert a[(120*320+76)*4] > 4
    i = (120*320+160)*4
    assert all(abs(v-e) < 3 for v, e in zip(a[i:i+3], (191, 128, 64)))
    assert b != a and b != c
    # The validation frame advances the film-grain seed even though it
    # precedes the recording. Also replay from the frame 30 checkpoint.
    for script in ("wait=6", "wait=43 rewind=8 resume wait=4"):
        run(game, "--script", script, "--record-input", game / "fx.penrec", "--shot", game / "live.png")
        run(game, "--replay", game / "fx.penrec", "--shot", game / "playback.png")
        assert shot_pixels(game / "live.png") == shot_pixels(game / "playback.png"), script
    print("[PASS] per-surface color shifts, FXAA, bloom, sharpening, grain, flare, outlines and replay")

    # A trimmed histogram meters only the colored half of the frame.
    # An uncut frame with dt = 0 keeps the previous exposure, a cut jumps
    # to the new target. Repeat the same sequence with a nonzero delta.
    header[68], header[152] = 0, 0
    header[181:195] = [1, 0, -6, 6, 3, 1, 0.6, 0.9, 0, -10, 6, 0.18, 0, 0]
    first = [*header, *draw]
    second = first.copy()
    second[192] = 0.045
    third = second.copy()
    third[194] = 1

    def grey_at(stops):
        light = ((0.5 + 0.055) / 1.055)**2.4 * 2**stops
        return round(255 * (1.055 * light**(1 / 2.4) - 0.055))

    lum = sum(w * ((v + 0.055) / 1.055)**2.4
              for w, v in zip((0.2126, 0.7152, 0.0722), (0.75, 0.5, 0.25)))
    start = math.log2(0.18) - (math.floor(math.log2(lum)*16) + 0.5)/16
    for dt in (0, 0.5):
        second[193] = dt
        make_frames(game, first, second, third)
        run(game, "--script", "shot=a shot=b shot=c", "--shots", str(game))
        values = [shot_pixels(game / f"{name}.png")[i+1] for name in "abc"]
        expected = [grey_at(start), grey_at(start - 2*(1 - math.exp(-dt))), grey_at(start - 2)]
        assert all(abs(v-e) <= 2 for v, e in zip(values, expected)), (dt, values, expected)
    # Skipping readback for the middle frame must preserve the exposure
    # state used for the last frame. Invalid percentile pairs are rejected.
    third[194] = 0
    make_frames(game, first, second, third)
    run(game, "--script", "shot=a shot=b shot=c", "--shots", str(game))
    run(game, "--script", "shot=begin wait=1 shot=end", "--shots", str(game))
    assert shot_pixels(game / "end.png") == shot_pixels(game / "c.png")
    # The validation frame is not recorded. Its bright sky should affect
    # a subsequent zero-delta frame equally live and on replay.
    opening = first.copy()
    opening[52:55] = [1, 1, 1]
    make_frames(game, first, first, startup=opening, save_clock=True)
    run(game, "--frames", "1", "--record-input", game / "meter.penrec", "--shot", game / "live.png")
    run(game, "--replay", game / "meter.penrec", "--shot", game / "playback.png")
    live = shot_pixels(game / "live.png")
    assert live[i+1] < grey_at(start) - 25
    assert live == shot_pixels(game / "playback.png")
    second[187] = 0.91
    make_frames(game, first, second)
    result = run(*development_steps(game, 2))
    assert "rejected=1" in result.stdout, result
    print("[PASS] metered exposure, trimmed luminance, dark adaptation and camera cuts")


def check_lighting_layers(tmp, run):
    game = tmp / "layers"
    prepare_mesh(game)
    assets = game / "assets"
    (assets / "catalog.json").write_text(json.dumps({
        "meshes": ["quad.mesh.json"],
        "materials": ["solid.json", "glass.json", "overlay.json"], "sounds": [],
    }))
    for name in ("solid", "glass", "overlay"):
        (assets / f"{name}.json").write_text(lit_material(
            blend=name == "glass", overlay=name == "overlay",
        ))
    (assets / "mesh.wgsl").write_text("""
        @group(0) @binding(4) var sky: texture_cube<f32>;
        @group(0) @binding(6) var sky_sampler: sampler;
        @group(0) @binding(5) var lut: texture_2d<f32>;
        @group(0) @binding(7) var<uniform> light: array<vec4f,28>;
        @group(0) @binding(8) var<storage, read> probes: array<vec4f>;
        @group(1) @binding(0) var<uniform> draw: array<vec4f,11>;
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
          return mat4x4f(draw[0], draw[1], draw[2], draw[3]) * vec4f(p, 1.0);
        }
        @fragment fn fragment() -> @location(0) vec4f {
          if (draw[10].w < 0.0) {
            let green = textureLoad(lut,vec2i(31,0),0).r;
            let sky_color = textureSampleLevel(sky, sky_sampler, vec3f(1,0,0), 5.0).b;
            return vec4f(probes[0].x * light[12].w, green * 0.5, sky_color, 1.0);
          }
          return draw[10];
        }
    """)
    header = frame(False)[:266]
    header[8], header[235] = 0, 0
    header[157:159] = [0, 0]
    header[30] = -1

    def draw(material, z, color):
        model = IDENTITY.copy()
        model[14] = z
        return [0, material, *model, 4, *color, 0]

    def render(first, second):
        make_frames(game, first, second)
        result = run(game, "--script", "shot=a shot=b", "--shots", str(game))
        assert "rejected=0" in result.stdout, result
        i = (120*320+160)*4
        return [tuple(shot_pixels(game / f"{name}.png")[i:i+3]) for name in "ab"]

    header[3] = 2
    near = draw(1, -0.2, [1, 0, 0, 0.5])
    far = draw(1, 0.2, [0, 0, 1, 0.5])
    # Change packet order at constant count. The previous frame's depth
    # order is invalid even though every material and mesh ID is the same.
    for count in (2, 64):
        header[3] = count
        clear = draw(1, 0.1, [0, 0, 0, 0]) * (count - 2)
        for rgb in render(header+near+clear+far, header+far+clear+near):
            assert all(abs(v-e) <= 1 for v, e in zip(rgb, [128, 0, 64])), rgb
    header[3] = 2
    solid = draw(0, 0, [0, 0.5, 0, 1])
    hidden = draw(2, 0.2, [0, 0, 1, 1])
    visible = draw(2, -0.2, [0, 0, 1, 1])
    a, b = render(header+solid+hidden, header+visible+solid)
    assert all(abs(v-e) <= 1 for v, e in zip(a, [0, 89, 76])) and b[:2] == (0, 0) and abs(b[2]-242) <= 1, (a, b)

    header[3] = 1
    header[74:83] = [0, 0, 0.25]*3
    header[87] = 1
    header[117:122] = [7, 1, 1, 1, 5]
    probe = draw(0, 0, [0, 0, 0, -1])
    first = header+probe+[0.375]+[0]*26+[1]
    first[170] = 1
    for rgb in render(first, header+probe):
        assert all(abs(v-e) <= 1 for v, e in zip(rgb, [96, 128, 64])), rgb
    # Perspective grid, local emitting medium, then a different grid
    # resolution and a second color with no history crossing the change.
    header[36:52] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, -1.01, -1, 0, 0, -0.101, 0]
    header[127], header[220], header[229], header[233:235] = 2, 2, 1, [1, 1]
    fog = [0, 0, 0, -0.5, 5, 5, 5, 1, 0, 0, 0, 2, 0, 0, 0]
    first = header+solid+fog
    header[233], fog[11:14] = 2, [0, 0, 2]
    a, b = render(first, header+solid+fog)
    assert a[0] > 45 and b[2] > 45 and a[2] == b[0] == 0 and a[1] < 125, (a, b)
    # Keep one grid resolution so the second blue medium reuses the
    # first frame's red lighting even when only the last shot is requested.
    first[233] = header[233]
    a, b = render(first, header+solid+fog)
    last = game / "last.png"
    run(game, "--frames", "2", "--screenshot", str(last))
    rgb = shot_pixels(last)
    assert b[0] > 0 and b[2] > 0, (a, b)
    assert rgb == shot_pixels(game / "b.png")
    print("[PASS] transparent draw order, occluded overlays, sky cube, resident probes and local volume tiers")


def oit_fixture(game, samples, *, opacity=0.5, weighted=False):
    prepare_mesh(game)
    assets = game / "assets"
    (assets / "catalog.json").write_text(json.dumps({
        "meshes": ["quad.mesh.json"],
        "materials": ["red.json", "blue.json", "green.json", "fallback.json"], "sounds": [],
    }))
    # Both quads cover the same pixels. Vary only clip w so an inverted
    # depth weight swaps the visible red and blue contributions.
    position = ("let w = select(3.5, 2.0, draw[8].r > 0.0); return vec4f(p * w, w);"
                if weighted else "return vec4f(p, 1.0);")
    vertex = f"""
        @group(1) @binding(0) var<uniform> draw: array<vec4f,11>;
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {{
          {position}
        }}
    """
    for name, color, shader in [
        ("red", [1, 0, 0, opacity], """
            // @fragment fn fragment(fake: Invalid) -> @location(0) vec4f {
            @fragment fn fragment(@builtin(position) pos: vec4<f32>, @builtin(front_facing) front: bool,)
              -> @location(0) vec4<f32> {
              return select(vec4f(0), draw[8], front && pos.w > 0.0);
            }
        """),
        ("blue", [0, 0, 1, opacity], """
            struct Pixel { @builtin(position) screen: vec4f }
            @fragment fn fragment(/* ignored: ) */ p: Pixel) -> @location(0) vec4f {
              return select(vec4f(0), draw[8], p.screen.w > 0.0);
            }
        """),
        ("green", [0, 1, 0, opacity], """
            @fragment fn fragment() -> @location(0) vec4f { return draw[8]; }
        """),
        ("fallback", [0, 1, 0, opacity], """
            struct Color { @location(0) result: vec4f }
            @fragment fn fragment() -> Color { return Color(draw[8]); }
        """),
    ]:
        (assets / f"{name}.json").write_text(lit_material(name + ".wgsl", blend=True, color=color))
        (assets / f"{name}.wgsl").write_text(vertex + shader)

    header = frame(False)[:266]
    header[8], header[67], header[235], header[257] = 0, samples, 0, 1
    header[157:159] = [0, 0]
    r, b, g, fallback = [[0, material, *IDENTITY, *([0]*6)] for material in range(4)]
    if weighted:
        header[3] = 2
        make_frames(game, header+r+b, header+b+r)
        return header+r+b, header+b+r
    header[3] = 3
    make_frames(game, header+r+b+g, header+g+b+r, header+fallback+b+r)
    return header+r+b+g, header+g+b+r


def check_weighted_depth(directory):
    a, b = [shot_pixels(directory / f"{name}.png") for name in ("near", "reverse")]
    i = (120*320+160)*4
    red, green, blue = a[i:i+3]
    assert a == b and red > 2*blue and blue > green, (a[i:i+3], b[i:i+3])


def check_oit(tmp, run):
    for samples in (1, 4):
        game = tmp / f"weighted-{samples}"
        first, second = oit_fixture(game, samples)
        run(game, "--script", "shot=a shot=b shot=c", "--shots", str(game))
        a, b, c = [shot_pixels(game / f"{name}.png") for name in "abc"]
        i = (120*320+160)*4
        assert a == b and all(abs(v-74) <= 2 for v in a[i:i+3]), (samples, a[i:i+3], b[i:i+3])
        # A nonstandard output remains in the sorted pass after both weighted layers.
        assert all(abs(v-e) <= 2 for v, e in zip(c[i:i+3], [48, 128, 48])), (samples, c[i:i+3])
        second[257] = 0
        make_frames(game, first, second)
        run(game, "--script", "shot=d shot=e", "--shots", str(game))
        assert shot_pixels(game / "d.png") == a
        e = shot_pixels(game / "e.png")
        assert e[i] > e[i+2] > e[i+1], e[i:i+3]
        depth = tmp / f"weighted-depth-{samples}"
        oit_fixture(depth, samples, weighted=True)
        run(depth, "--script", "shot=near shot=reverse", "--shots", str(depth))
        check_weighted_depth(depth)
    print("[PASS] depth weights, order-independent mesh layers, custom fragment inputs and sorted fallback at 1× and 4× MSAA")


def area_fixture(game):
    prepare_mesh(game)
    assets = game / "assets"
    (assets / "catalog.json").write_text(json.dumps({
        "meshes": ["quad.mesh.json"],
        "materials": ["plain.json", "first.json", "second.json"], "sounds": [],
    }))
    (assets / "plain.json").write_text(lit_material())
    (assets / "mesh.wgsl").write_text("""
        #include "pen/lights.wgsl"
        struct Corner { @builtin(position) pos: vec4f, @location(0) world: vec3f };
        @vertex fn vertex(@location(0) p: vec3f) -> Corner {
          return Corner(vec4f(p, 1.0), vec3f(p.xy, 0.0));
        }
        @fragment fn fragment(c: Corner) -> @location(0) vec4f {
          let n = vec3f(0,0,1);
          let light = clustered_area_lights(c.world,n,n,vec3f(1.0),0.0,vec3f(0.04),0.5);
          return vec4f(light,1.0);
        }
    """)
    cookie = [[255, 0, 0, 255], [0, 0, 255, 255]]
    for name in ("first", "second"):
        (assets / f"{name}.json").write_text(lit_material(texture=name + ".png"))
        (assets / f"{name}.png").write_bytes(png(2, 1, 8, 6, bytes([0] + cookie[0] + cookie[1])))
        cookie.reverse()
    header = frame(False)[:266]
    header[8], header[67], header[235] = 0, 1, 0
    header[157:159] = [0, 0]
    draw = [0, 0, *IDENTITY, *([0]*6)]

    def light(kind, color, width=1, height=1, texture=0):
        return [kind, 0, 0, 1, 1, 0, 0, 0, -1, 0, *color, 1, width, height, 10, texture, 0]

    header[262] = 3
    shapes = [*header, *draw, *light(0, [1, 0, 0]), *light(1, [0, 1, 0]), *light(2, [0, 0, 1], 1, 0.08)]
    header[262] = 1
    red = [*header, *draw, *light(3, [1, 1, 1], texture=2)]
    blue = [*header, *draw, *light(3, [1, 1, 1], texture=3)]
    make_frames(game, shapes, red, blue)
    return shapes, red, blue


def check_area_lights(tmp, run):
    game = tmp / "area"
    shapes, red, blue = area_fixture(game)
    run(game, "--script", "shot=a shot=b shot=c", "--shots", str(game))
    a, b, c = [shot_pixels(game / f"{name}.png") for name in "abc"]

    def sample(data, x):
        i = (120*320+x)*4
        return tuple(data[i:i+3])

    r, g, t = sample(a, 160)
    assert r > g > t > 0, (r, g, t)
    for x, red_side, blue_side in ((40, b, c), (280, c, b)):
        assert sample(red_side, x)[0] > 15 and sample(red_side, x)[1:] == (0, 0), sample(red_side, x)
        assert sample(blue_side, x)[2] > 15 and sample(blue_side, x)[:2] == (0, 0), sample(blue_side, x)
    r, g, t = sample(b, 160)
    assert r > 20 and abs(r-t) <= 3 and g == 0, (r, g, t)
    red[-6] = -1
    make_frames(game, shapes, red)
    assert "rejected=1" in run(*development_steps(game, 2)).stdout
    print("[PASS] rectangular, disk and tube lights, changing projected textures and invalid intensity")


def decal_fixture(game, samples):
    """The middle strip has two overlapping paint coats. Keep draw order within one material."""
    prepare_mesh(game)
    assets = game / "assets"
    (assets / "catalog.json").write_text(json.dumps({
        "meshes": ["quad.mesh.json"],
        "materials": ["plain.json", "receive.json", "multiply.json", "paint.json"], "sounds": [],
    }))
    (assets / "plain.json").write_text(lit_material(aberration=True))
    (assets / "receive.json").write_text(lit_material(aberration=True, decals=True, ormTexture="orm.png"))
    (assets / "mesh.wgsl").write_text("""
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
          return vec4f(p, 1.0);
        }
        @fragment fn fragment() -> @location(0) vec4f {
          // Avoid a UNORM tie at 127.5 across devices.
          return vec4f(0.75, 128.0/255.0, 0.25, 1.0);
        }
    """)
    (assets / "white.png").write_bytes(png(1, 1, 8, 6, bytes([0, 255, 255, 255, 255])))
    for name, mode, color in (("multiply", "lit", [0.5, 1, 0, 1]), ("paint", "unlit", [0, 1, 0, 1])):
        (assets / f"{name}.json").write_text(json.dumps({
            "shader": "mesh.wgsl", "texture": "white.png", "lighting": mode, "color": color,
        }))

    def box(x, mirrored=False, z=0.5):
        return [-0.16 if mirrored else 0.16, 0, 0, 0,
                0, 0, 0.25, 0, 0, -0.5, 0, 0, x, 0, z, 1]

    header = frame(False)[:266]
    header[8], header[235] = 0, 0
    header[157:159] = [0, 0]
    header[59:62] = [0, 0, 1]
    header[67] = samples
    header[6], header[263] = 4, 2
    draw = [0, 0, *IDENTITY, *([0]*6)]
    ordinary = [3, *box(-0.2), 0.5, 2, *box(-0.6), 1, 3, *box(-0.2), 0.5, 2, *box(0, z=1.5), 1]
    pbr = [3, *box(0.2, True), 1, 1, 1, 1, 1, 0.25, 0, 0.125, 0.8,
           2, *box(0.6), 1, 1, 1, 1, 1, 0.25, 0, 0.875, 0.8]
    first = [*header, *draw, *ordinary, *pbr]
    second = first.copy()
    second[267] = 1
    make_frames(game, first, second, first)
    return first, second


def check_decals(tmp, run):
    for samples in (1, 4):
        game = tmp / f"decals-{samples}"
        first, second = decal_fixture(game, samples)
        run(game, "--script", "shot=a shot=b shot=c", "--shots", str(game))
        a, b, c = [shot_pixels(game / f"{name}.png") for name in "abc"]
        assert a == c
        plain = (191, 128, 64)
        for x, target in [(64, (96, 128, 0)), (128, (48, 223, 16)), (160, plain),
                          (192, (32, 32, 32)), (256, (223, 223, 223))]:
            for data, color in ((a, plain), (b, target)):
                i = (120*320+x)*4
                rgb = tuple(data[i:i+3])
                assert all(abs(v-e) <= 1 for v, e in zip(rgb, color)), (samples, x, rgb, color)
    # The upper 3x3 remains invertible, but a zero bottom row has no 4x4 inverse.
    first[-26+16] = 0
    second[266+24+17] = 1.5
    make_frames(game, first, second)
    assert "rejected=2" in run(*development_steps(game, 2)).stdout
    print("[PASS] stencil-masked decal receivers, multiplicative and paint batches, mirrored PBR boxes at 1× and 4× MSAA")


def check_outdoors(tmp, run):
    game = tmp / "landscape"
    prepare_mesh(game)
    header = frame_header()
    header[20:52] = 2 * IDENTITY
    header[59:65] = [0.2, -1, 0.1, 1, 0.98, 0.93]
    header[67] = header[69] = 1
    header[198] = header[200] = 1
    header[205:211] = [1] * 6
    # Look straight down with the camera one metre above the heightmap.
    header[20:36] = [1, 0, 0, 0, 0, 0, 1, 0, 0, -1, 0, 0, 0, 0, -1, 1]
    header[46] = -1

    def patch(x, h):
        return [65001, 12, 2, 2, 1, 1, x, -0.5, 1, 5, h, h, h, h]

    water = [65002, 17, 0.3, -0.1, 0, 8, 0, 1, 0.2, 0.04, 0, 0.2, 0.5, 0, 0.1, 0.3, 0.4, 0, 2]
    origin = b'{"version":1,"entries":[]}'
    first = header + [5260632, 4, 0, len(origin), *origin] + patch(-1, 0.2) + patch(0, 0.9) + water
    second = header + [5260632, 3] + patch(-1, 0.9) + patch(0, 0.2) + water
    third = header + [5260632, 2] + patch(-1, 0.2) + patch(0, 0.9)
    make_frames(game, first, second, third)
    run(game, "--script", "shot=a shot=b shot=c", "--shots", str(game))
    a, b, c = [shot_pixels(game / f"{name}.png") for name in "abc"]

    def pixel(image, x, y):
        at = (320*y + x) * 4
        return image[at:at+3]

    # The higher patch remains visible above the water, the lower one is submerged.
    assert pixel(a, 80, 120) != pixel(c, 80, 120)
    assert pixel(b, 240, 120) != pixel(a, 240, 120)
    assert pixel(a, 80, 15) == pixel(b, 80, 15) != bytes(3)
    assert pixel(a, 240, 120) == pixel(c, 240, 120)
    assert pixel(c, 80, 15) == bytes(3)
    print("[PASS] terrain patch updates, depth-tested water and multiple extension draws")

    # A clear sky, a cloudy frame and a return to the same clear sky.
    # Run both versions of the depth shader at the same camera pose.
    header[20:36] = IDENTITY
    header[36:52] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, -1.01, -1, 0, 0, -0.101, 0]
    header[258] = 1
    for samples in (1, 4):
        header[67] = samples
        cloudy = header.copy()
        cloudy[153:156] = [0.85, 0.15, 0.05]
        make_frames(game, header, cloudy, header)
        run(game, "--script", "shot=a shot=b shot=c", "--shots", str(game))
        a, b, c = [shot_pixels(game / f"{name}.png") for name in "abc"]
        assert a == c and a != b, samples
        assert pixel(a, 160, 10) != pixel(a, 160, 210)
        assert sum(abs(x-y) > 3 for x, y in zip(a, b)) > 500, samples
    print("[PASS] physical atmosphere, cloud noise and depth at 1× and 4× MSAA")


def motion_fixture(game, kind, samples=4):
    prepare_mesh(game)
    assets = game / "assets"
    (assets / "mesh.wgsl").write_text(MESH.split("@fragment")[0].replace(
        "return draw.model *", """return mat4x4f(scene[4],scene[5],scene[6],scene[7]) *
        mat4x4f(scene[0],scene[1],scene[2],scene[3]) * draw.model *""") + """
        @fragment fn fragment(@builtin(position) pixel: vec4f) -> @location(0) vec4f {
          return vec4f(vec3f(select(0.0,1.0,fract(pixel.x/16.0)<0.5)),1.0);
        }
    """)
    def picture(moving):
        header = frame(False)[:266]
        header[8], header[67], header[73], header[235] = 0, samples, 1, int(kind == "skin")
        header[157:159] = [0, 0]
        header[237:240] = [1, 0.1, 16]
        model = IDENTITY.copy()
        model[0] = 0.6
        model[12] = 0 if moving or kind not in ("object", "inferred") else -0.2
        skin = IDENTITY.copy()
        if kind == "skin" and not moving:
            skin[12] = -1/3
        if kind in ("camera", "cut") and not moving:
            header[32] = -0.2
        if kind == "cut" and moving:
            header[194] = 1
        if kind == "focus":
            header[240:244] = [2, 0.01, 0.9, 0.08]
        if kind == "temporal":
            header[167], header[245] = 1, 1
            model[0] = 0.608
        tail = [0, 0, 0, *skin] if kind == "skin" else []
        if kind == "object" and moving:
            header[244] = 1
            prev = model.copy()
            prev[12] = -0.2
            tail = [0, *prev]
        return [*header, 0, 0, *model, *([0]*6), *tail]
    first, second = picture(False), picture(True)
    static = second.copy()
    if kind == "object":
        static[244] = 0
        static = static[:-17]
    make_frames(game, first, second, static, save_clock=True)
    return first, second


def check_motion(tmp, run):
    # The same 32-pixel shift from three independent sources must blur
    # the stripes equally, then stop affecting them on the next frame.
    # A plain draw without a motion record infers its shift from the last frame.
    for kind in ("object", "inferred", "skin", "camera", "cut", "focus"):
        game = tmp / f"motion-{kind}"
        motion_fixture(game, kind)
        run(game, "--script", "shot=a shot=b shot=c", "--shots", str(game))
        start = (120*320+148)*4
        a, b, c = [shot_pixels(game / f"{name}.png")[start:start+64:4] for name in "abc"]
        if kind == "focus":
            assert a == b == c and all(80 < v < 175 for v in b), b
        else:
            assert max(a) > 225 and min(a) == 0 and a == c, (kind, a, c)
            if kind == "cut":
                assert b == a, b
            else:
                assert all(110 < v < 145 for v in b), (kind, b)
    check_inferred(tmp, run)
    print("[PASS] rigid, inferred, skeletal and camera motion, stopping, cuts and depth of field")

    game = tmp / "temporal"
    first, second = motion_fixture(game, "temporal", 1)
    run(game, "--script", "shot=a shot=b shot=c", "--shots", str(game),
        "--record-input", game / "history.penrec")
    run(game, "--frames", "3", "--shot", game / "skipped.png")
    run(game, "--replay", game / "history.penrec", "--shot", game / "replay.png")
    a, b, c, skipped, replay = [shot_pixels(game / f"{name}.png") for name in ("a", "b", "c", "skipped", "replay")]
    assert a != b and c == skipped == replay
    second[238] = 0.251
    make_frames(game, first, second)
    result = run(*development_steps(game, 2))
    assert "rejected=1" in result.stdout, result
    print("[PASS] jittered camera, skipped readbacks and replay preserve temporal history")


def check_inferred(tmp, run):
    # Two draws share a mesh and material. A move must blur only its own
    # draw, whatever the order, and a wrap across the scene must not blur.
    game = tmp / "motion-pairs"
    first, _ = motion_fixture(game, "inferred")

    def picture(*places):
        packet = first[:266]
        packet[3] = len(places)
        for x in places:
            model = IDENTITY.copy()
            model[0], model[5], model[12] = 0.2, 0.3, x
            packet += [0, 0, *model, *([0]*6)]
        return packet

    def stripes(before, after, x):
        make_frames(game, picture(*before), picture(*after), save_clock=True)
        run(game, "--script", "shot=a shot=b", "--shots", str(game))
        start = (120*320+x)*4
        row = shot_pixels(game / "b.png")[start:start+128:4]
        return max(row)-min(row)

    assert stripes((-0.6, 0.3), (-0.6, 0.5), 224) < 60
    assert stripes((-0.6, 0.3), (0.5, -0.6), 224) < 60
    assert stripes((-0.6, 0.3), (0.5, -0.6), 48) > 220
    assert stripes((0.95,), (-0.6,), 48) > 220


def scale_fixture(game):
    prepare_mesh(game)
    assets = game / "assets"
    (assets / "mesh.wgsl").write_text("""
        @group(0) @binding(0) var<uniform> scene: array<vec4f,43>;
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
          return mat4x4f(scene[4],scene[5],scene[6],scene[7]) * vec4f(p,1.0);
        }
        @fragment fn fragment(@builtin(position) pixel: vec4f) -> @location(0) vec4f {
          return vec4f(pixel.xy/vec2f(320,240),-scene[41].w*0.5,1.0);
        }
    """)
    def picture(scale, samples, upscale):
        hdr = frame(False)[:266]
        hdr[8], hdr[67], hdr[69], hdr[235], hdr[259] = 0, samples, scale, 0, upscale
        hdr[157:159] = [0, 0]
        return hdr + [0, 0, *IDENTITY, *([0]*6)]
    first = picture(1, 1, 0)
    second = picture(0.5, 4, 0)
    third = picture(0.5, 1, 1)
    make_frames(game, first, second, third, save_clock=True)
    return picture


def scene_sprite_fixture(game):
    picture = scale_fixture(game)
    assets = game / "assets"
    material = assets / "filter.material.json"
    material.write_text(json.dumps({**json.loads(material.read_text()), "scene_filter": False}))
    (assets / "filter.wgsl").write_text(VERTEX + """
    @group(0) @binding(4) var world: texture_2d<f32>;
    @fragment fn fragment(c: Corner) -> @location(0) vec4f {
        let size = textureDimensions(world);
        let sample = textureLoad(world,vec2i(size/2u),0);
        return vec4f(sample.rg, f32(size.x)/320.0,1.0);
    }
    """)

    def layer(scale, mesh):
        p = scene_packet(picture, 1)
        p[52:55] = [.125, .75, .375]
        p[8], p[69] = 1, scale
        if not mesh:
            p = p[:266]
            p[3] = 0
        return p + [0, 0, 320, 240, 0, 0, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0]

    make_frames(game, layer(1, True), layer(.5, True), layer(1, False), save_clock=True)


def check_scene_sprites(tmp, run):
    # Rust Pen 11402b7 samples the linear scene before post-processing.
    # A reused target ID after a resize must still pick up the new view.
    game = tmp / "scene-sprite"
    scene_sprite_fixture(game)
    run(game, "--script", "shot=a shot=b shot=c", "--shots", str(game))
    start = (120*320+160)*4
    for shot, expected in zip("abc", [(128, 128, 255), (64, 64, 127), (32, 191, 255)]):
        actual = shot_pixels(game / (shot+".png"))[start:start+3]
        assert all(abs(a-b) <= 1 for a, b in zip(actual, expected)), (shot, list(actual))
    print("[PASS] ordinary sprite samples full, reduced and clear-only linear scene targets")


def check_render_scale(tmp, run):
    # RG encodes actual fragment coordinates, B the scene mip level bias.
    # Window size stays constant while attachments and sample counts change.
    game = tmp / "scale"
    picture = scale_fixture(game)
    def check(expected):
        run(game, "--script", "shot=a shot=b shot=c", "--shots", str(game))
        for shot, goal in zip("abc", expected):
            data = shot_pixels(game / (shot+".png"))
            start = (120*320+160)*4
            rgb = data[start:start+3]
            assert len(data) == 320*240*4 and all(abs(v-e) <= 2 for v, e in zip(rgb, goal)), (shot, rgb, goal)

    check([(128, 128, 0), (64, 64, 0), (64, 64, 128)])
    make_frames(game, picture(0.5, 4, 1), picture(0.75, 4, 1), picture(0.4, 4, 1))
    check([(64, 64, 128), (96, 96, 53), (51, 51, 169)])
    make_frames(game, picture(0.6, 1, 1), picture(1, 1, 0), picture(0.5, 1, 0))
    check([(77, 77, 94), (128, 128, 0), (64, 64, 0)])
    print("[PASS] spatial and temporal upscaling, texture bias and changing scene targets")

    # Timed headless frames without shots should still advance the budget.
    # Sample frames 29 and 30 on either side of the hold interval, then
    # compare the guest's trace with the same run under a generous budget.
    fixed = picture(0.75, 1, 0)
    make_frames(game, fixed, fixed, save_clock=True)
    for budget, target in [("0.000001", 48), ("100000", 96)]:
        run(game, "--frame-budget", budget, "--trace", str(game / budget),
            "--script", "wait=28 shot=before shot=after", "--shots", str(game))
        for shot, expected in [("before", 96), ("after", target)]:
            data = shot_pixels(game / (shot + ".png"))
            start = (120*320+160)*4
            assert abs(data[start] - expected) <= 2, (budget, shot, data[start], expected)
    tight = (game / "0.000001").read_bytes()
    assert len(tight.splitlines()) == 30 and tight == (game / "100000").read_bytes()
    print("[PASS] frame budget scales the scene after 30 pictures and preserves the guest trace")


def animation_fixture(game):
    prepare_mesh(game)
    assets = game / "assets"
    path = assets / "quad.mesh.json"
    quad = json.loads(path.read_text())
    root = quad["skeleton"][0]
    root["translation"][0] = 0.1
    quad["skeleton"].append(dict(name="leaf", parent=0, translation=[0, 0, 0],
                                 rotation=[0, 0, 0, 1], scale=[1]*3))
    quad["skin"][0]["node"] = 1
    quad["skin"][0]["inverseBind"] = IDENTITY.copy()
    quad["skin"][0]["inverseBind"][12] = -0.1
    quad["clips"] = [
        dict(name="left", duration=2, channels=[
            dict(node=1, path="translation", interpolation="linear",
                 times=[0, 1], values=[0, 0, 0, -0.8, 0, 0])]),
        dict(name="right", duration=2, channels=[
            dict(node=1, path="translation", interpolation="step",
                 times=[0, 1], values=[0, 0, 0, 0.8, 0, 0])]),
        dict(name="spline", duration=2, channels=[
            dict(node=1, path="translation", interpolation="cubic",
                 times=[0, 1], values=[0, 0, 0, 0, 0, 0, -1.6, 0, 0, 0, 0, 0, -0.4, 0, 0, 0, 0, 0])]),
    ]
    quad["morphs"] = [dict(positions=[0.6, 0, 0]*4, normals=[1, 0, 0]*4)]
    quad["colors"] = [0, 0.75, 0, 1]*4
    path.write_text(json.dumps(quad))
    (assets / "mesh.wgsl").write_text("""
        @group(3) @binding(0) var<storage, read> bones: array<mat4x4f>;
        struct V { @builtin(position) pos: vec4f, @location(0) color: vec3f }
        @vertex fn vertex(@location(0) p: vec3f) -> V {
          return V(vec4f(p,1), vec3f(1,0,0));
        }
        @vertex fn vertex_skinned(@location(0) p: vec3f, @location(1) n: vec3f,
            @location(9) j: vec4u, @location(13) tint: vec4f) -> V {
          let point = bones[j.x] * vec4f(p*vec3f(0.1,1,1),1);
          return V(point,vec3f(n.x,tint.y,n.z));
        }
        @fragment fn fragment(v: V) -> @location(0) vec4f { return vec4f(v.color,1.0); }
    """)
    header = frame(False)[:266]
    header[8], header[67], header[235] = 0, 1, 0
    header[157:159] = [0, 0]
    draw = [0, 0, *IDENTITY, *([0]*6)]

    def pose(layers, override=None, morph=False):
        hdr = header.copy()
        hdr[165] = len(layers)
        tail = [v for clip, time, weight in layers for v in (0, clip, time, weight, 0)]
        if override is not None:
            hdr[235] = 1
            bone = IDENTITY.copy()
            bone[12] = override
            tail.extend([0, 0, 0, *bone])
        if morph:
            hdr[236] = 3
            # Repeated weights add. A missing target contributes nothing.
            tail.extend([0, 0, 0, 0.25, 0, 0, 0, 0.75, 0, 0, 9, 1])
        return hdr + draw + tail

    # x = -0.4 with wrapping, +0.4 from a weighted pair, then 0.06
    # after adding the morph delta before scaling and overriding the bone.
    first = pose([(2, 2.5, 1)])
    second = pose([(0, 1, 1), (1, -0.75, 3)])
    third = pose([(0, 0.5, 1)], override=0, morph=True)
    make_frames(game, first, second, third)
    return first, second, third

def check_animation(tmp, run):
    game = tmp / "animation"
    first, second, third = animation_fixture(game)
    run(game, "--script", "shot=a shot=b shot=c", "--shots", str(game))
    images = [shot_pixels(game / f"{name}.png") for name in "abc"]
    for image, x, morph in zip(images, (96, 224, 169), (False, False, True)):
        start = 120*320*4
        row = image[start:start+320*4]
        points = [i for i in range(320) if row[i*4+1] > 100]
        assert points and abs(points[0]+points[-1]+1-2*x) <= 2, (points, x)
        rgb = row[x*4:x*4+3]
        if morph:
            assert 160 <= rgb[0] <= 190 and abs(rgb[0]-rgb[2]) <= 1, rgb
        else:
            assert rgb[0] == 0 and rgb[2] > 220, rgb
    # Give two instances of the same mesh different poses and opposite
    # shapes. The next frame drops both morphs and the third uses one.
    pair = first[:266]
    pair[3], pair[165], pair[236] = 2, 2, 2
    pair += first[266:290]*2 + [0, 0, 0.5, 1, 0, 1, 1, 1, 1, 0]
    pair += [0, 0, 0, 1, 0, 1, 0, -0.5]
    make_frames(game, pair, first, third)
    run(game, "--script", "shot=d shot=e shot=f", "--shots", str(game))
    result = shot_pixels(game / "d.png")
    def pixel(x):
        at = (120*320+x)*4
        return result[at:at+3]
    assert pixel(106) == images[2][(120*320+169)*4:(120*320+169)*4+3], pixel(106)
    assert pixel(283)[0] == 0 and pixel(283)[2] > 208, pixel(283)
    assert pixel(160)[1] == 0, pixel(160)
    assert [shot_pixels(game / f"{name}.png") for name in "ef"] == [images[0], images[2]]
    print("[PASS] hierarchical clips, negative time, layer blending, overrides and morph normals")


def scene_packet(picture, samples):
    # Populate the camera, exposure and atmosphere defaults required by Rust.
    frame = picture(1, samples, 0)
    frame[59] = frame[127] = frame[229] = frame[70] = 1
    frame[183:193] = [-6, 6, 3, 1, .1, .9, 0, -10, 6, .18]
    frame[199], frame[214], frame[216], frame[238], frame[239], frame[243] = .18, 1, .5, .05, 8, .025
    return frame


def reflection_fixture(game, budget=2, samples=1):
    picture = scale_fixture(game)
    (game/"assets"/"mesh.wgsl").write_text("""
        @group(0) @binding(0) var<uniform> scene: array<vec4f,43>;
        @group(0) @binding(6) var linear_sampler: sampler;
        @group(0) @binding(10) var cubes: texture_cube_array<f32>;
        @group(0) @binding(11) var<uniform> probes: array<vec4f,41>;
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
          return vec4f(p,1.0);
        }
        @fragment fn fragment(@builtin(position) pixel: vec4f) -> @location(0) vec4f {
          if scene[7].w == 0.0 {
            let rgb = abs(vec3f(scene[2].z,scene[1].z,scene[0].z));
            return vec4f(select(rgb,rgb.bgr,scene[19].x > 0.5),0.0);
          }
          if probes[0].x == 0.0 { return vec4f(0,0,0,1); }
          let ray = select(vec3f(0,0,-1),vec3f(0,1,0),pixel.x > 160.0);
          let value = textureSampleLevel(cubes, linear_sampler, ray, i32(probes[1].w), select(0.0,4.0,pixel.y > 120.0));
          return vec4f(value.rgb,1.0);
        }
    """)
    def probe(revision=1, flag=0, faces=budget, position=0):
        frame = scene_packet(picture, samples)
        frame[171] = 1
        frame[218] = faces
        return frame + [2,revision,10,flag, position,0,0, 0,0,0, 4,4,4, 1, 0,0,0, 2,2,2, 20]
    make_frames(game, probe(),probe(),probe(),startup=probe(faces=0),save_clock=True)
    return probe

def check_reflections(tmp, run):
    game = tmp / "local-reflections"
    probe = reflection_fixture(game)

    def capture():
        run(game, "--script", "shot=a shot=b shot=c", "--shots", game)
        return [shot_pixels(game / (name+".png")) for name in "abc"]

    def pixel(frame, x=80, y=60):
        start = (y*320+x)*4
        return tuple(frame[start:start+3])

    a, b, c = capture()
    assert a == b and pixel(a) == (0, 0, 0)
    red = pixel(c)
    assert red[0] > 220 and red[1:] == (0, 0)
    assert pixel(c, 240) == (0, red[0], 0)
    rough = pixel(c, 80, 180)
    assert 145 < rough[0] < 180 and all(30 < v < 60 for v in rough[1:]), rough
    run(game, "--frames", "3", "--shot", game / "skip.png")
    assert shot_pixels(game / "skip.png") == c

    # Start with a completed cube. Retain it until a revision change
    # or explicit capture request has replaced all six faces.
    for cause in (dict(revision=2), dict(flag=1)):
        replacement = probe(faces=3, position=1, **cause)
        make_frames(game, probe(faces=6), replacement, replacement)
        first, half, complete = capture()
        assert first == half == c
        assert pixel(complete) == red[::-1]
    make_frames(game, probe(faces=6), probe(faces=6, position=1), probe(revision=2, faces=0, position=1))
    assert all(image == c for image in capture())
    # A revision change during the initial capture must discard stale faces.
    changed = probe(revision=2, faces=3, position=1)
    make_frames(game, probe(faces=3), changed, changed)
    first, half, complete = capture()
    assert pixel(first) == pixel(half) == (0, 0, 0)
    assert pixel(complete) == red[::-1]
    print("[PASS] local reflections, GGX filtering, capture budgets, skipped frames and cube replacement")


def solid_fixture(game, samples=1):
    picture = scale_fixture(game)
    assets = game / "assets"
    (assets / "mesh.wgsl").write_text("""
        struct Out {
            @builtin(position) clip: vec4f,
            @location(0) n: vec3f,
            @location(1) uv: vec2f,
        };
        @vertex fn vertex(@location(0) p: vec3f, @location(1) n: vec3f, @location(2) uv: vec2f) -> Out {
            return Out(vec4f(p,1.0),n,uv);
        }
        @fragment fn fragment(v: Out) -> @location(0) vec4f {
            return vec4f(0.5+v.uv,abs(v.n.z),1.0);
        }
    """)
    def slab(left, right):
        # Equivalent faces may use non-unit normals.
        return [6, 2,0,0,right*2,0, -1,0,0,-left,0, 0,1,0,0.5,0,
                0,-1,0,0.5,0, 0,0,1,0.6,0, 0,0,-1,-0.2,0]

    def packet(*brushes, draw=False):
        result = scene_packet(picture, samples)
        if not draw:
            result = result[:266]
            result[3] = 0
        result[4:6] = [len(brushes), sum(map(len,brushes))]
        return result + sum(brushes, [])

    first = packet(slab(-0.75, -0.125), slab(0.125, 0.75))
    second = packet(slab(-0.625, 0.625))
    third = packet(draw=True)
    make_frames(game, first, second, third, startup=packet(), save_clock=True)
    return first, second, third



def check_solids(tmp, run):
    game = tmp / "solid-planes"
    first, second, _ = solid_fixture(game)
    run(game, "--script", "shot=a shot=b shot=c", "--shots", game)
    a, b, c = [shot_pixels(game / (name + ".png")) for name in "abc"]

    def pixel(frame, x):
        start = (120*320+x)*4
        return tuple(frame[start:start+3])

    # The first two packets contain no mesh draws. Check the gap, the
    # dominant-axis UVs and the face normal, then replace the entire brush.
    assert pixel(a, 160) == pixel(a, 20) == (0, 0, 0)
    for x, red in [(80, 64), (240, 192)]:
        r, g, blue = pixel(a, x)
        assert abs(r-red) <= 1 and abs(g-128) <= 1 and blue > 230
    assert pixel(b, 160)[2] > 230 and pixel(b, 20) == (0, 0, 0)
    # The last packet removes both brushes and loads a catalog mesh lazily.
    assert pixel(c, 20)[1] > 230

    broken = second.copy()
    broken[267] = 1e-8
    make_frames(game, first, broken)
    result = run(*development_steps(game, 2), "--shot", game / "rejected.png")
    assert "rejected=1" in result.stdout, result
    assert shot_pixels(game / "rejected.png") == a
    print("[PASS] convex brush geometry, UV projection, replacement and rejected planes")


def particle_fixture(game, samples=1):
    picture = scale_fixture(game)
    assets = game / "assets"
    # Two frames in a sheet. The advancing emitter selects the second tile.
    texels = bytes([255, 0, 0, 255]*8 + [0, 255, 0, 255]*8)
    (assets / "sheet.png").write_bytes(png(16, 8, 8, 6, (bytes([0])+texels)*8))
    (assets / "sheet.material.json").write_text(json.dumps({
        "shader": "mesh.wgsl", "texture": "sheet.png", "lighting": "unlit", "color": [1, .7, 1, 1],
    }))
    catalog = json.loads((assets / "catalog.json").read_text())
    sheet = len(catalog["materials"])
    catalog["materials"].append("sheet.material.json")
    (assets / "catalog.json").write_text(json.dumps(catalog))

    def emitter(mat, x, clock, color, additive=0, rate=1, spread=0):
        model = IDENTITY.copy()
        model[12:15] = [x, .35, .35]
        return [mat, *model, 123, clock, .95, rate, 1, 0, 0, 0, 0, spread, 0, 0, 0, .1,
                .45, .45, *color, *color, additive, 0, 0, 2 if mat == sheet else 1, 1, 2]

    def packet(emitters, points):
        result = scene_packet(picture, samples)[:266]
        result[3], result[166], result[246] = 0, len(emitters), len(points)
        return result + sum(emitters, []) + sum(points, [])

    strip = [[7, 0, 0, x, -.4, .45, .25, 0, 0, 1, .85, 0] for x in (-.8, 0, .8)]
    beam = [[8, 0, 1, x, -.4, .45, .1, 0, 1, 0, .7, 0] for x in (-.3, .3)]
    def spray(clock):
        return [emitter(sheet, -.5, clock, [1]*4),
                emitter(0, .5, clock, [1, 0, 0, .8]),
                emitter(0, .5, clock, [0, 0, 1, .6], additive=1),
                emitter(0, 0, clock, [.3, .5, .2, .5], rate=16, spread=.28)]
    first = packet(spray(.25), strip + beam)
    second = packet(spray(.75), strip)
    last = packet([emitter(sheet, -.5, 1.5, [1]*4)], strip[:1])
    make_frames(game, first, second, last, startup=first, save_clock=True)
    return first, second, last


def check_particles(tmp, run):
    game = tmp / "billboards"
    first, second, last = particle_fixture(game)
    run(game, "--script", "shot=a shot=b shot=c", "--shots", game)
    a, b, c = [shot_pixels(game / (name+".png")) for name in "abc"]

    def rgb(frame, x, y):
        start = (y*320+x)*4
        return tuple(frame[start:start+3])

    assert rgb(a, 80, 78)[0] > 230 and rgb(a, 80, 78)[1] == 0
    assert rgb(b, 80, 78) in ((0, 178, 0), (0, 179, 0))
    assert rgb(a, 240, 78)[0] > 200 and rgb(a, 240, 78)[2] > 145
    assert rgb(a, 160, 168)[1] > 170 and rgb(a, 160, 168)[2] > 210
    assert rgb(b, 160, 168)[1] == 0 and rgb(b, 160, 168)[2] > 210
    assert not any(c[0::4]+c[1::4]+c[2::4])

    # The clock and seed alone should reproduce the same picture.
    run(game, "--frames", "2", "--shot", game / "skip.png")
    assert shot_pixels(game / "skip.png") == b
    invalid = first.copy()
    invalid[266+21] = -1
    bad_width = second.copy()
    bad_width[266+4*47+6] = -1
    make_frames(game, invalid, bad_width, last)
    assert "rejected=2" in run(*development_steps(game, 3)).stdout
    print("[PASS] seeded spray, flipbooks, additive particles, ribbon strips and invalid packets")


def grid_fixture(game):
    picture = scale_fixture(game)
    (game / "assets/mesh.wgsl").write_text("""
        //#include "pen/environment.wgsl"
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
          return vec4f(p,1.0);
        }
        @fragment fn fragment(@builtin(position) pix: vec4f) -> @location(0) vec4f {
          if sky_light.probe_counts.w != 2.0 { return vec4f(0,0,0,1); }
          let n = vec3f(0,0,1);
          let light = ddgi_packed_ambient(vec3f(0.0,0.0,0.75),n,n);
          if pix.x < 80.0 { return vec4f(probe_data[0].x*0.25,probe_data[3].x*0.125,0,1); }
          if pix.x < 160.0 { return vec4f(textureLoad(sky_table,vec2i(5,37),0).rgb,1); }
          return vec4f(light.rgb*0.5,1.0);
        }
    """)
    def lighting(rgb, enabled=True):
        result = scene_packet(picture, 1)
        result[74:80] = list(rgb) * 2
        result[117:125] = [1, 3, 3, 3, .5, -.5, -.5, .25]
        result[261] = int(enabled)
        return result

    a = lighting([0.6, 0.02, 0.02])
    b = lighting([0.02, 0.1, 0.7])
    b[194] = 1
    c = lighting([0]*3, False)
    make_frames(game, a, b, c, startup=a, save_clock=True)
    return a, b, c


def check_indirect(tmp, run, pen):
    import os
    import re

    game = tmp / "probes"
    red, blue, off = grid_fixture(game)
    run(game, "--script", "shot=a shot=b shot=c", "--shots", game)

    def sample(name, x):
        buf = shot_pixels(game / (name + ".png"))
        start = (120*320+x)*4
        return tuple(buf[start:start+3])

    # Inspect the published layout, a raw irradiance texel, and the light
    # actually reaching the material after interpolation and visibility.
    assert sample("a", 40) == (64, 96, 0)
    assert sample("a", 120)[0] > 200 and sample("b", 120)[2] > 200
    assert sample("a", 240)[0] > 50 and sample("a", 240)[2] < 5
    assert sample("b", 240)[0] < 5 and sample("b", 240)[2] > 65
    assert all(sample("c", x) == (0, 0, 0) for x in (40, 120, 240))

    # Cross the warmup interval on skipped frames. A wide scene should
    # automatically select the camera grid and a second distant cascade.
    wide = red.copy()
    wide[117:125] = [0]*8
    wide[268] = 12
    make_frames(game, red, off, wide, startup=red, save_clock=True)
    run(game, "--script", "wait=15 shot=wide", "--shots", game)
    assert sample("wide", 40) in ((127, 191, 0), (128, 191, 0)), sample("wide", 40)
    assert sample("wide", 120)[0] > 180, sample("wide", 120)
    print("[PASS] diffuse probe lighting, exposure cuts, disable and automatic near/far grids")

    # The moved quad ends at x=.04+.04+.67=.75, exactly a grid plane
    # when evaluated like the Rust corner transform. Adding the translation
    # first pushes it past the plane and dirties four adjacent probes.
    start = red.copy()
    start[117:125] = [1, 8, 4, 4, .25, 0, 0, 0]
    start[268] = start[273] = .04
    start[280:283] = [.08, .125, .125]
    moved = start.copy()
    moved[272], moved[280] = .04, .67
    make_frames(game, start, moved, moved, startup=start, save_clock=True)
    result = subprocess.run(
        [pen, "run", str(game), "--gpu", "--headless", "--frames", "8",
         "--size", "320x240", "--screenshot", game / "boundary.png"],
        env=dict(os.environ, PEN_GPU_TIMES="1"), text=True, capture_output=True, check=True,
    )
    work = re.findall(r"^gpu at (\d+): .*? probes (\d+) rays (\d+)", result.stderr, re.MULTILINE)
    settled = [(int(n), int(rays)) for frame, n, rays in work if int(frame) >= 3]
    assert len(settled) >= 3, result.stderr
    # 32 probes per refresh plus a quarter of the 16 dirty cells.
    assert set(settled) == {(36, 36*96)}, work
    print("[PASS] transformed geometry ending on a probe boundary matches Rust's refresh budget")


def ray_fixture(game, samples=1, reservoirs=False):
    picture = scale_fixture(game)
    assets = game / "assets"
    (assets / "mesh.wgsl").write_text("""
        @group(1) @binding(0) var<uniform> model: mat4x4f;
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
          return model * vec4f(p,1.0);
        }
        @fragment fn fragment() -> @location(0) vec4f {
          return vec4f(0.35,0.35,0.35,1.0);
        }
    """)
    if reservoirs:
        (assets / "mesh.wgsl").write_text("""
            #include "pen/lights.wgsl"
            @group(1) @binding(0) var<uniform> model: mat4x4f;
            struct Corner { @builtin(position) position: vec4f, @location(0) world: vec3f };
            @vertex fn vertex(@location(0) p: vec3f) -> Corner {
              let world = model * vec4f(p,1.0);
              return Corner(world,world.xyz);
            }
            @fragment fn fragment(c: Corner) -> @location(0) vec4f {
              let albedo = select(0.15,0.3,(u32(c.position.x) & 8u) != 0u);
              let light = clustered_light(c.world,vec3f(0.0,0.0,-1.0),c.position,c.world.z);
              return vec4f(albedo*(0.3+light),1.0);
            }
        """)
    mesh = json.loads((assets / "quad.mesh.json").read_text())
    mesh["normals"] = [0, 0, -1]*4
    (assets / "quad.mesh.json").write_text(json.dumps(mesh))
    a = scene_packet(picture, samples)
    a[3] = 2
    a[59:65] = [-1, 0, 1, 1, 1, 1]
    a[74:80] = [0.06, 0.1, 0.8]*2
    block = IDENTITY.copy()
    block[0], block[5], block[12], block[14] = 0.2, 0.55, 0.35, -0.3
    a += [0, 0, *block, *([0]*6)]
    b = a.copy()
    c = a.copy()
    if reservoirs:
        a[260] = b[260] = c[260] = 3
        for packet in (b, c):
            packet[168] = 1
            packet.extend([-0.5, 0.3, -1.5, 3, 0, 3.0, 0, 0, 0, -1, -1, -1, 1, 1])
        c[261] = 1
    else:
        b[260] = 1
        c[260] = 2
    make_frames(game, a, b, c, startup=a if reservoirs else b, save_clock=True)
    return a, b, c


def moving_shadow(game, late_mesh=False):
    _, shadow, _ = ray_fixture(game)
    # The second draw is the occluder. Move it along x, then drop its
    # instance while retaining the receiver and the same underlying mesh.
    moved = shadow.copy()
    moved[-24 + 2 + 12] = 0.79
    if late_mesh:
        # Start with mesh 1. Adding mesh 0 on the next frame grows both
        # buffers. The wider occluder with half the scale casts the same shadow.
        assets = game / "assets"
        catalog = json.loads((assets / "catalog.json").read_text())
        mesh = json.loads((assets / "quad.mesh.json").read_text())
        mesh["positions"][::3] = [-2, 2, 2, -2]
        (assets / "wide.mesh.json").write_text(json.dumps(mesh))
        catalog["meshes"].insert(0, "wide.mesh.json")
        (assets / "catalog.json").write_text(json.dumps(catalog))
        shadow[-48] = shadow[-24] = moved[-48] = 1
        moved[-24 + 2] *= 0.5
    removed = shadow[:-24]
    removed[3] = 1
    make_frames(game, shadow, moved, removed, startup=shadow, save_clock=True)


def check_rays(tmp, run):
    for samples in (1, 4):
        game = tmp / f"traced-{samples}"
        plain, shadows, bounce = ray_fixture(game, samples)
        run(game, "--script", "shot=a shot=b shot=c wait=10 shot=d", "--shots", game)
        a, b, c, d = [shot_pixels(game / (name+".png")) for name in "abcd"]

        # An offset occluder casts its shadow onto the centre of the quad.
        # Tier two adds the blue sky bounce. The filter accumulates across
        # intervening ticks even when no images are requested.
        center = (120*320+160)*4
        assert a[center] == 89 and b[center] == 22
        assert b[center+2] == b[center] and c[center+2] > c[center]
        assert c != d and d[center+2] > d[center]
        assert b[(120*320+40)*4] == 89

        # A rewind must reconstruct exactly the same history and sample
        # sequence as an uninterrupted 14-frame run.
        run(game, "--script", "wait=16 rewind=8 resume wait=5", "--shot", game / "back.png",
            "--record-input", game / "trace.penrec")
        run(game, "--replay", game / "trace.penrec", "--shot", game / "again.png")
        assert shot_pixels(game / "back.png") == d == shot_pixels(game / "again.png")

        # Switching to DDGI exercises secondary hits reading packed probe
        # lighting. The ambient visibility pass also comes from the tracer.
        combined = bounce.copy()
        combined[71] = combined[261] = 1
        make_frames(game, bounce, combined, plain, startup=bounce, save_clock=True)
        run(game, "--script", "shot=one shot=both shot=off", "--shots", game)
        both = shot_pixels(game / "both.png")
        assert both != shot_pixels(game / "one.png") and both[center] < 30
        assert shot_pixels(game / "off.png") == a

        # Tier three adds a green point light, then switches from the
        # radiance cache to probes. The material shades the light itself, so
        # its stripes keep their contrast. No shadow map is budgeted here:
        # only a ray can darken the band beside the occluder.
        game = tmp / f"resampled-{samples}"
        _, lit, _ = ray_fixture(game, samples, reservoirs=True)
        run(game, "--script", "shot=a shot=b shot=c wait=10 shot=d", "--shots", game)
        a, b, c, d = [shot_pixels(game / (name+".png")) for name in "abcd"]
        run(game, "--script", "wait=14", "--shot", game / "final.png")
        assert shot_pixels(game / "final.png") == d
        off = lit.copy()
        off[260] = 0
        loose = lit.copy()
        loose[-2] = 0
        make_frames(game, off, loose, startup=off, save_clock=True)
        run(game, "--script", "shot=off shot=loose", "--shots", game)
        off, loose = [shot_pixels(game / (name+".png")) for name in ("off", "loose")]

        def green(image, x):
            return image[(120*320+x)*4+1]

        for image in (b, c, d):
            for x in (36, 44, 100, 236, 312):
                assert abs(green(image, x)-green(off, x)) <= 1 < green(a, x), (x, green(image, x), green(off, x))
            assert green(image, 44) > 2*green(a, 44)
            for x in (252, 268):
                assert green(image, x) <= green(a, x)+1 < green(off, x)-10, (x, green(image, x))
        # Lights of different colors overlap without dimming each other, and
        # light through the back of a surface keeps its shadow map.
        block, lamp = lit[-38:-14], lit[-14:]
        open_view = lit[:-38] + [*block[:14], 50, *block[15:]]
        colors = open_view + lamp + [*lamp[:4], 0, 0, 3.0, *lamp[7:-1], 2]
        colors[168] = 2
        shader = game / "assets/mesh.wgsl"
        plain = shader.read_text()
        back = plain.replace("let light = clustered_light(c.world,vec3f(0.0,0.0,-1.0),c.position,c.world.z);",
                             "let cell = cluster_ranges[cluster_of(c.position,c.world.z)];"
                             "let light = cluster_light_sample(cluster_lights[cluster_indices[cell.x]],"
                             "c.world,vec3f(0.0,0.0,-1.0),true).radiance;")
        assert back != plain
        behind = open_view + [-0.5, 0.3, 2.5, 4, *lamp[4:]]
        for name, code, packet in (("colors", plain, colors), ("behind", back, behind)):
            shader.write_text(code)
            flat = packet.copy()
            flat[260] = 0
            make_frames(game, flat, flat, startup=flat, save_clock=True)
            run(game, "--script", "shot=flat", "--shots", game)
            make_frames(game, packet, packet, startup=packet, save_clock=True)
            run(game, "--script", "wait=20 shot=traced", "--shots", game)
            flat, traced = [shot_pixels(game / (n+".png")) for n in ("flat", "traced")]
            for x in (36, 44, 100, 236, 268):
                at = (120*320+x)*4
                assert max(abs(p-q) for p, q in zip(flat[at:at+3], traced[at:at+3])) <= 1, (name, x)
            assert flat[(120*320+44)*4+1] > 45
        shader.write_text(plain)
        # Only 256 lights are traced. The rest keep their own shadows and take
        # nothing from the traced ones.
        crowd = lit.copy()
        lamp = crowd[-14:]
        del crowd[-14:]
        crowd[168] = 257
        for i in range(256):
            crowd += [50+i, *lamp[1:-1], 100+i]
        crowd += lamp
        make_frames(game, crowd, crowd, startup=crowd, save_clock=True)
        run(game, "--script", "shot=crowd", "--shots", game)
        assert abs(green(shot_pixels(game / "crowd.png"), 268)-green(off, 268)) <= 1
        # A light that asks for no shadows is never blocked.
        assert abs(green(loose, 268)-green(off, 268)) <= 1
    print("[PASS] ray-traced shadows, ambient visibility, sky bounce, reservoirs, probe switch, rewind and replay")


def diffusion_fixture(game, samples=1):
    picture = scale_fixture(game)
    assets = game / "assets"
    (assets / "mesh.wgsl").write_text("""
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
          return vec4f(p,1.0);
        }
        @fragment fn fragment(@builtin(position) p: vec4f) -> @location(0) vec4f {
          let panel = (p.x > 160.0) != (p.y > 120.0);
          return vec4f(vec3f(select(0.0,1.0,panel)),1.0);
        }
    """)
    skin = {"shader": "mesh.wgsl", "color": [1,1,1,1], "lighting": "unlit", "subsurface": True}
    (assets / "mesh.material.json").write_text(json.dumps(skin))
    skin["subsurface"] = False
    (assets / "filter.material.json").write_text(json.dumps(skin))
    a = scene_packet(picture, samples)
    b = a.copy()
    b[267] = 1
    make_frames(game, a, b, a, startup=a)


def check_diffusion(tmp, run):
    for samples in (1, 4):
        game = tmp / f"diffuse-{samples}"
        diffusion_fixture(game, samples)
        run(game, "--script", "shot=a shot=b shot=c", "--shots", game)
        a, b, c = [shot_pixels(game / (name+".png")) for name in "abc"]
        assert a == c
        # The red profile is wider than the green and blue profiles.
        # Removing the material bit must restore both hard edges.
        for x, y, expected in ((159, 60, (7, 2, 1)), (40, 119, (5, 2, 1))):
            i = 4*(y*320+x)
            assert all(abs(v-e) <= 1 for v, e in zip(a[i:i+3], expected))
            assert list(b[i:i+3]) == [0, 0, 0]
    print("[PASS] subsurface diffusion along both axes and material changes at 1× and 4× MSAA")


def line_fixture(game, samples=1):
    picture = scale_fixture(game)
    scene = scene_packet(picture, samples)
    # The quad at z=.5 hides the back line and attenuates the X-ray.
    def stroke(y, z, layer):
        return [-.8, y, z, 10, .8, y, z, 0, 0, 0, 1, 1, 0, 1, layer, 0]

    world = [.4, .25, *stroke(.7, .8, 0), *stroke(.4, .8, 1),
             *stroke(.1, .8, 2), *stroke(-.2, .2, 0)]
    # The second segment continues the first dash period around a corner.
    overlay = [.4, .25, 16, 200, 0, 8, 96, 200, 0, 12, 1, 0, 0, 1, 12, 1, 0, 1,
               96, 200, 0, 8, 96, 230, 0, 12, 1, 0, 0, 1, 12, 1, 0, 3]
    lines = scene + [5260632, 2, 65006, len(world), *world, 65006, len(overlay), *overlay]
    make_frames(game, lines, scene, lines, startup=lines, save_clock=True)


def check_lines(tmp, run):
    for samples in (1, 4):
        game = tmp / f"lines-{samples}"
        line_fixture(game, samples)
        run(game, "--script", "shot=a shot=b shot=c", "--shots", game)
        a, b, c = [shot_pixels(game / (name+".png")) for name in "abc"]
        assert a == c

        def pixel(image, x, y):
            i = 4*(y*320+x)
            return list(image[i:i+3])

        assert pixel(a, 160, 36) == pixel(b, 160, 36)
        assert 60 < pixel(a, 160, 72)[2] < 100
        assert pixel(a, 160, 108) == pixel(a, 160, 144)
        assert pixel(a, 160, 144)[2] > 220
        # The corner is 8 px into a dash. A restarted path would paint y=210.
        assert pixel(a, 96, 202) == pixel(a, 96, 220) == [255, 0, 0]
        assert pixel(a, 96, 210) == pixel(b, 96, 210)
    print("[PASS] depth-tested, X-ray, on-top and connected dashed screen lines at 1× and 4× MSAA")


def outline_packets(game, samples=1, animated=False):
    picture = scale_fixture(game)
    (game/"assets"/"mesh.wgsl").write_text("""
        @group(1) @binding(0) var<uniform> model: mat4x4f;
        @group(3) @binding(0) var<storage, read> bones: array<mat4x4f>;
        @vertex fn vertex_skinned(@location(0) p: vec3f, @location(9) j: vec4u) -> @builtin(position) vec4f {
            return model * bones[j.x] * vec4f(p, 1.0);
        }
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
            return model * vec4f(p, 1.0);
        }
        @fragment fn fragment() -> @location(0) vec4f { return vec4f(0.0,0.0,0.0,1.0); }
    """)
    scene = scene_packet(picture, samples)[:266]
    scene[3] = 3

    def quad(w, h, x, z):
        model = IDENTITY.copy()
        model[0], model[5], model[12], model[14] = w, h, x, z
        return [0, 0, *model, *([0]*6)]

    scene.extend(quad(.25, .25, -.4, 0) + quad(.25, .25, .4, 0) + quad(.17, .45, -.25, -.2))
    if animated:
        path = game/"assets"/"quad.mesh.json"
        mesh = json.loads(path.read_text())
        mesh["morphs"] = [dict(positions=[0, .5, 0]*4)]
        path.write_text(json.dumps(mesh))
        scene[235:237] = [1, 1]
        bone = IDENTITY.copy()
        bone[12] = -.5
        scene.extend([0, 0, 0, *bone, 0, 0, 0, 1])
    styles = [2, 0, .0001, 1, 0, 0, 1, 0, 1, 0, 1, 8, 2, .5,
              0, 0, 1, 1, 1, 1, 0, 1, 4, 0, 0]
    # The last style for the same draw wins. Invalid draw IDs are skipped.
    values = styles + [0, 1, 1, 1, 0, 0, 4, 0]
    outlines = scene + [5260632, 1, 65007, len(values), *values]
    clipped = outlines.copy()
    clipped[-len(values)+1] = 2
    return outlines, scene, clipped


def outline_fixture(game, samples=1, animated=False):
    outlines, scene, clipped = outline_packets(game, samples, animated)
    make_frames(game, outlines, scene, clipped, startup=outlines, save_clock=True)


def check_outlines(tmp, run):
    for samples in (1, 4):
        game = tmp / f"outline-{samples}"
        animated = samples == 4
        outline_fixture(game, samples, animated)
        run(game, "--script", "shot=a shot=b shot=c", "--shots", game)
        a, b, c = [shot_pixels(game / (name+".png")) for name in "abc"]

        def color(data, x, y=120):
            at = 4*(y*320+x)
            return list(data[at:at+3])

        edge = 56 - (20 if animated else 0)
        assert 200 < color(a, edge-7)[0] < color(a, edge-2)[0]
        assert color(c, edge-7) == [0, 0, 0] and color(c, edge-2)[0] > 220
        assert 110 < color(a, 60)[0] < 140 and 110 < color(a, 107)[1] < 140
        assert color(a, edge+84)[1] > 220 and color(a, 183)[2] > 220
        assert color(b, 60) == color(b, 107) == color(b, 183) == [0, 0, 0]
        if animated:
            assert color(a, 90, 72)[0] > 220 and color(a, 90, 85)[0] < 140
    print("[PASS] jump-flood styles, hidden fill, explicit radius, skin and morph targets")


def shape_fixture(game, samples=1):
    picture = scale_fixture(game)
    assets = game / "assets"
    material = assets / "filter.material.json"
    material.write_text(json.dumps({**json.loads(material.read_text()), "scene_filter": False}))
    (assets / "filter.wgsl").write_text(VERTEX + """
        @fragment fn fragment(c: Corner) -> @location(0) vec4f { return vec4f(0,0,1,1); }
    """)
    scene = scene_packet(picture, samples)
    if samples == 1:
        scene = scene[:266]
        scene[3] = 0
    scene[8] = 1
    scene.extend([90, 8, 24, 210, 0, 0, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0])

    def shape(rect, kind, gradient, clip=(0, 0, 0, 0)):
        return [*rect, 18, 12, 4, 0, 1, 0, 0, 1, 0, 1, 0, 1, 1, 1, 1, 1,
                0, 0, .6, .75, kind, 3, gradient, 0, 5, 6, 3, 10, *clip]

    base = shape([20, 20, 160, 60], 0, 1)
    top = shape([20, 90, 160, 64], 17, 2) + shape([20, 170, 190, 36], 18, 0, (30, 170, 110, 30))
    layers = scene + [5260632, 2, 65008, len(top), *top, 65008, len(base), *base]
    make_frames(game, layers, scene, layers, startup=layers, save_clock=True)


def check_shapes(tmp, run):
    for samples in (1, 4):
        game = tmp / f"shapes-{samples}"
        shape_fixture(game, samples)
        run(game, "--script", "shot=a shot=b shot=c", "--shots", game)
        a, b, c = [shot_pixels(game / (name+".png")) for name in "abc"]
        assert a == c

        def pixel(x, y, image=a):
            i = 4*(y*320+x)
            return list(image[i:i+3])

        assert pixel(100, 44) == pixel(100, 122, b) == [0, 0, 255]
        assert pixel(40, 44)[0] > 210 and pixel(162, 44)[1] > 210
        assert pixel(56, 21) == [255]*3
        assert pixel(100, 122)[0] > 245 and 120 < pixel(60, 122)[0] < 155
        assert pixel(100, 180) == [255, 0, 0] and pixel(146, 180) == pixel(146, 180, b)
    print("[PASS] 2D shapes, gradients, borders, rounded clipping and sprite layering")


def world_fixture(game, samples=1):
    picture = scale_fixture(game)
    assets = game / "assets"
    (assets / "sheet.png").write_bytes(png(4, 2, 8, 6, bytes([0] + [255, 0, 0, 255]*2 + [0, 255, 0, 255]*2)*2))
    (assets / "mesh.material.json").write_text(json.dumps({"shader": "mesh.wgsl", "texture": "sheet.png",
                                                           "color": [1]*4, "lighting": "lit"}))
    scene = scene_packet(picture, samples)
    if samples == 1:
        scene = scene[:266]
        scene[3] = 0

    def sprite(material, x, y, layer, tint, flip=0):
        return [material, x, y, 80, 52, .5, .5, 0, layer, 0, 0, 1, 1, *tint, 1, 1, 1, 1, flip, 0, 4, 2]

    def packet(time, flags, rotation=0):
        cells = [1, 2, 1+(2 << 19), 0, 2+(1 << 16), 1]
        tiles = [0, -135, 105, 45, 28, 3, 2, 2, 1, time, 2, 1, 1, 1, 1, *cells]
        layers = sprite(-1, -60, -8, 1, [0, 0, 1, 1]) + sprite(0, -60, 8, 1, [1]*4)
        layers += sprite(0, 65, -38, 0, [1]*4, 1) + sprite(-1, 65, 16, -1, [1, 1, 0, 1])
        world = [0, 0, 1, rotation, 1, 4, 0, flags, *tiles, *layers]
        return scene + [5260632, 1, 65009, len(world), *world]

    first = packet(0, 4)
    make_frames(game, first, packet(.5, 0), packet(1, 4, .25), startup=first, save_clock=True)


def check_world(tmp, run):
    for samples in (1, 4):
        game = tmp / f"world-{samples}"
        world_fixture(game, samples)
        run(game, "--script", "shot=a shot=b shot=c", "--shots", game)
        a, b, c = [shot_pixels(game / (name+".png")) for name in "abc"]

        def pixel(image, x, y):
            i = 4*(y*320+x)
            return list(image[i:i+3])

        red, green, blue = [255, 0, 0], [0, 255, 0], [0, 0, 255]
        assert pixel(a, 35, 30) == pixel(a, 130, 30) == red
        assert pixel(a, 85, 30) == pixel(b, 130, 30) == green
        assert pixel(a, 80, 120) == blue and pixel(b, 80, 120) == red
        assert pixel(a, 200, 158) == green and pixel(a, 250, 158) == red
        assert pixel(c, 35, 30) != red and pixel(c, 130, 30) == red
    print("[PASS] 2D camera, tile animation, sprite order across atlases and nine-slice flips")


def radiance_fixture(game, samples=1):
    picture = scale_fixture(game)
    scene = scene_packet(picture, samples)
    if samples == 1:
        scene = scene[:266]
        scene[3] = 0

    def packet(mode, left, spacing, levels):
        lamp = [0, left, 120, 25, 0, 3, 0, 0, 1]
        slab = [1, 200, 80, 60, 80, 0, 2, 0, 1]
        sprite = [-1, 0, 0, 240, 150, .5, .5, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, *([0]*8)]
        layer = sprite if mode == 2 else []
        values = [0, 0, 1, 0, 0, len(layer)//25, 2, mode, spacing, 4, levels, .125, .5, .25, *layer, *lamp, *slab]
        return scene + [5260632, 1, 65009, len(values), *values]

    a = packet(1, 80, 8, 0)
    make_frames(game, a, packet(2, 135, 16, 2), a, startup=a, save_clock=True)


def check_radiance(tmp, run):
    for samples in (1, 4):
        game = tmp / f"radiance-{samples}"
        radiance_fixture(game, samples)
        run(game, "--script", "shot=a shot=b shot=c", "--shots", game)
        a, b, c = [shot_pixels(game / (name+".png")) for name in "abc"]

        def pixel(image, x, y):
            i = 4*(y*320+x)
            return list(image[i:i+3])

        assert a == c
        assert pixel(a, 80, 120) == pixel(b, 135, 120) == [255, 32, 32]
        assert pixel(a, 220, 120) == pixel(b, 220, 120) == [32, 255, 32]
        assert all(abs(v-e) <= 2 for v, e in zip(pixel(a, 160, 120), [92, 127, 32]))
        # The overlay preserves the original scene beyond its sprite.
        assert pixel(a, 0, 0)[2] == 32 and pixel(b, 0, 0)[2] == 0
    print("[PASS] 2D light cascades, opaque backdrop, albedo overlay and grid changes")


def swarm_fixture(game, samples=1):
    picture = scale_fixture(game)
    scene = scene_packet(picture, samples)[:266]
    scene[3] = 0

    def swarm(flags):
        red = [-.6, .25, .6, 0, 1, 0, 0, 2, 1, 0, 0, 1, .2, 0, 0, 0]
        green = [.55, -.25, .4, 0, 0, 0, 0, 2, 0, 1, 0, 1, .3, 0, 0, 0]
        params = [128, .1, 0, -1, 0, 0, 0, 1, .5, .25, .1, flags, 0, 1, 1, 1]
        return scene + [5260632, 1, 65005, 48, *params, *red, *green]

    make_frames(game, swarm(0), swarm(0), swarm(16), startup=scene, save_clock=True)


def check_swarm(tmp, run):
    for samples in (1, 4):
        game = tmp / f"swarm-{samples}"
        swarm_fixture(game, samples)
        run(game, "--script", "shot=a shot=b shot=c", "--shots", game)
        a, b, c = [shot_pixels(game / (name+".png")) for name in "abc"]
        assert a == c

        def pixel(image, x, y):
            i = 4*(y*320+x)
            return list(image[i:i+3])

        assert pixel(a, 70, 90)[0] > 230 and pixel(b, 70, 90)[0] == 0
        assert pixel(b, 105, 90)[0] > 230 and pixel(a, 105, 90)[0] == 0
        assert pixel(b, 248, 150)[1] > 230
        run(game, "--script", "wait=1 shot=skip", "--shots", game)
        assert shot_pixels(game / "skip.png") == b
    print("[PASS] mesh particle pool, indirect draw, skipped readback and explicit reseeding")


def detail_fixture(game, samples=1, margin="0.0f"):
    picture = scale_fixture(game)
    assets = game / "assets"
    path = assets / "quad.mesh.json"
    quad = json.loads(path.read_text())
    for key in ("skeleton", "skin", "joints", "weights"):
        del quad[key]
    quad["lods"] = [{"indices": [0, 1, 2], "error": .01},
                    {"indices": [2, 3, 0], "error": .02}]
    path.write_text(json.dumps(quad))
    shader = assets / "mesh.wgsl"
    shader.write_text("// const bounds_margin = 0.0;\n" +
                      (f"  const bounds_margin: f32 = {margin};\n" if margin else "") +
                      shader.read_text())

    def packet(zoom):
        result = scene_packet(picture, samples)
        result[36] = result[41] = zoom
        return result

    a = packet(.25)
    make_frames(game, a, packet(.65), packet(1), startup=a, save_clock=True)


def check_detail(tmp, run):
    def sides(image):
        return tuple(image[4*(y*320+x)] > 50 for x,y in [(140,105),(180,135)])

    for samples in (1, 4):
        game = tmp / f"detail-{samples}"
        detail_fixture(game, samples)
        run(game, "--script", "shot=a shot=b shot=c", "--shots", game)
        a,b,c = [sides(shot_pixels(game / (name+".png"))) for name in "abc"]
        assert a == (True, False) and b == (False, True) and c == (True, True), (a,b,c)

    for name, margin in (("undeclared", ""), ("displaced", "0.5")):
        game = tmp / name
        detail_fixture(game, margin=margin)
        run(game, "--script", "shot=full", "--shots", game)
        assert sides(shot_pixels(game / "full.png")) == (True, True)
    print("[PASS] projected LOD errors and bounds opt-in for rigid meshes")


def cluster_fixture(game, samples=1):
    picture = scale_fixture(game)
    assets = game / "assets"
    path = assets / "quad.mesh.json"
    quad = json.loads(path.read_text())
    points = [[-1,-1,-2], [1,-1,-2], [1,1,-2], [-1,1,-2]]
    # Two leaves cover the quad. The root replaces them with one triangle.
    pack = struct.pack
    raw = pack("<4sBBHII", b"PMSH", 1, 130, 0, 4, 6)
    for i, point in enumerate(points):
        raw += pack("<8f", *point, 0, 0, 1, *quad["uvs"][2*i:2*i+2])
    raw += pack("<6H3I", *quad["indices"], 3, 2, 6)
    sphere = [0,0,-2,1.42]
    cone = [0,0,1,1]
    for i in range(2):
        raw += pack("<8f8I", *sphere, *cone, i*3,3,0,1,3,0,0,0)
    raw += pack("<6H5I", *quad["indices"], 3,9,2,2,1)
    for i in range(3):
        error, parent = (0,.02) if i < 2 else (.02,1e30)
        raw += pack("<20f8I", *sphere, *cone, *sphere, *sphere, error,parent,0,0,
                    i*3,3,0,1,0,2 if i < 2 else 0xffffffff,int(i==2),3)
    raw += pack("<9H", *quad["indices"], 0,1,2)
    path.write_bytes(raw)

    def packet(mode, threshold):
        base = scene_packet(picture, samples)
        base[36:52] = [1,0,0,0, 0,1,0,0, 0,0,-1.01,-1, 0,0,-.101,0]
        return base + [5260632, 1, 65010, 2, mode, threshold]

    first = packet(2, 16)
    make_frames(game, first, packet(2, .5), packet(1, 1), startup=first, save_clock=True)

def check_cluster(tmp, run):
    for samples in (1, 4):
        game = tmp / f"cluster-{samples}"
        cluster_fixture(game, samples)
        run(game, "--script", "shot=a shot=b shot=c", "--shots", game)
        a,b,c = [shot_pixels(game / (name+".png")) for name in "abc"]
        assert b == c
        assert a[4*(96*320+130)] == 0 and b[4*(96*320+130)] > 90
        assert a[4*(144*320+190)] > 120
    print("[PASS] packed meshlet hierarchy, screen-error thresholds and flat cluster draws")

def check_loose_clusters(tmp, pen, multi_draw):
    """Compare ordinary draws, flat clusters and a later perspective cut."""
    import os
    import re
    game = tmp / "loose"
    picture = scale_fixture(game)
    n = 24
    positions, indices = [], []
    for y in range(n+1):
        for x in range(n+1):
            u,v = 2*x/n-1, 2*y/n-1
            positions.extend([u,v,-2+0.2*u*v])
            if x*y:
                z = y*(n+1)+x
                indices.extend([z-n-2, z-n-1, z, z, z-1, z-n-2])
    vertices = (n+1)**2
    quad = dict(positions=positions, normals=[0,0,1]*vertices, uvs=[0,0]*vertices, indices=indices, lods=[])
    (game / "assets/quad.mesh.json").write_text(json.dumps(quad))

    def packet(mode):
        base = scene_packet(picture, 1)
        base[36:52] = [1,0,0,0, 0,1,0,0, 0,0,-1.01,-1, 0,0,-.101,0]
        return base + [5260632, 1, 65010, 2, mode, 16]

    make_frames(game, packet(0), packet(1), packet(2), startup=packet(0), save_clock=True)
    cache = tmp / "renderer-cache"

    def render(grouped):
        result = subprocess.run(
            [pen, "run", str(game), "--gpu", "--size", "320x240",
             "--script", "shot=a shot=b shot=c", "--shots", str(game)],
            env=dict(os.environ, XDG_CACHE_HOME=str(cache), PEN_GPU_TIMES="1",
                     PEN_GPU_MULTI_DRAW=os.getenv("PEN_GPU_MULTI_DRAW", "1") if grouped else "0"),
            text=True, capture_output=True, check=True,
        )
        counts = re.findall(r"gpu at \d+: draws (\d+).* meshlet_slots (\d+) multi_draw (true|false)", result.stderr)
        assert len(counts) >= 3, result.stderr
        draws = [int(x) for x,_,_ in counts[-3:]]
        slots = [int(n) for _,n,_ in counts[-3:]]
        assert slots[0] == 0 and slots[2] > slots[1] > 1, result.stderr
        assert all((flag == "true") == (grouped and multi_draw) for _, _, flag in counts), result.stderr
        # The third frame retests previously occluded meshlets. Both
        # phases submit slots, but they describe one logical draw.
        if grouped and multi_draw:
            assert draws == [1, 1, 1], result.stderr
        else:
            assert draws[0] == 1 and slots == [0, draws[1], 2 * draws[2]], result.stderr
        a,b,c = [shot_pixels(game / (name+".png")) for name in "abc"]
        assert a == b and a[4*(120*320+160)] > 90 and c[4*(120*320+160)] > 90
        return slots, b, c

    cold = render(False)
    files = list((cache / "pen/meshlets").glob("*/*"))
    assert len(files) == 2
    stamps = [item.stat().st_mtime_ns for item in files]
    assert render(True) == cold and stamps == [item.stat().st_mtime_ns for item in files]
    print("[PASS] loose mesh draws, flat-to-hierarchy transition and warm geometry cache")
