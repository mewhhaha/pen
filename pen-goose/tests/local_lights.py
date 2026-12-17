"""Read back the light lists and depth layers used by actual mesh fragments."""
import math
import os
import re
import subprocess

from images import shot_pixels
from instances import instance_assets
from mesh import IDENTITY, make_frames, scene_packet


BINDINGS = """
struct Light { position: vec4f, color: vec4f, axis: vec4f, shadow: vec4f, };
@group(0) @binding(0) var<uniform> camera: array<vec4f,43>;
@group(1) @binding(0) var<uniform> model: mat4x4f;
@group(2) @binding(1) var<storage, read> lamps: array<Light>;
@vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
  return mat4x4f(camera[4],camera[5],camera[6],camera[7]) *
         mat4x4f(camera[0],camera[1],camera[2],camera[3]) * model * vec4f(p,1.0);
}
"""


def light_run(pen, game, frames):
    result = subprocess.run(
        [pen, "run", "--game", game, "--gpu", "--headless", "--size", "320x240", "--shots", game,
         "--script", " ".join(f"shot=f{i}" for i in range(frames))],
        check=True, text=True, capture_output=True, env=dict(os.environ, PEN_GPU_TIMES="1"),
    )
    assert "rejected=0" in result.stdout, result
    times = [line for line in result.stderr.splitlines() if line.startswith("gpu at ")]
    assert len(times) == frames, result.stderr
    for line in times:
        fields = line.split(" recent_ms ")[1].split()
        values = dict(zip(fields[::2], map(float, fields[1::2]), strict=True))
        total = values.pop("total")
        assert set(values) == {
            "shadow", "culling", "volume", "scene", "probe_trace", "probe_blend",
            "probe_borders", "probe_relocate", "probe_pack", "subsurface", "opaque", "post", "overlay",
        }, line
        if values["shadow"] >= 0:
            assert math.isclose(sum(values.values()), total, rel_tol=1e-5, abs_tol=1e-5), line
        else:
            assert all(t == -1 for t in values.values()), line
    return [shot_pixels(game / f"f{i}.png") for i in range(frames)], times


def sample(pixels, x):
    start = (120 * 320 + x) * 4
    return tuple(pixels[start:start+3])


def check_local_lights(tmp, pen):
    game = tmp / "local-depth"
    header = scene_packet(instance_assets(game), 1)[:266]
    header[149:151] = [2, 32]
    header[168] = 2
    (game / "assets/mesh.wgsl").write_text(BINDINGS + """
    @group(2) @binding(4) var maps: texture_depth_2d_array;
    @fragment fn fragment() -> @location(0) vec4f {
        // The two lamps may appear in either order. The cube points down -Z on side 5.
        let spot = select(0u, 1u, lamps[0].shadow.y > 0.5);
        let cube = 1u-spot;
        let a = textureLoad(maps,vec2i(textureDimensions(maps)/2u),i32(lamps[spot].shadow.x),0);
        let b = textureLoad(maps,vec2i(textureDimensions(maps)/2u),i32(lamps[cube].shadow.x)+5,0);
        return vec4f(select(0.0,1.0,a < 1.0),select(0.0,1.0,b < 1.0),0.0,1.0);
    }
    """)
    spot = [0, 0, 1.5, 4, 1, 1, 1, 0, 0, -1, 0.8, 0.6, 1, 7]
    cube = [0.6, 0, 1.5, 4, 1, 1, 1, 0, 0, -1, -1, -1, 1, 8]

    def picture(offset, lights):
        transform = IDENTITY.copy()
        transform[0] = transform[5] = 0.28
        transform[12] = offset
        return [*header, 0, 0, *transform, *([0]*6), *lights]

    first = picture(0, spot + cube)
    reordered = picture(0, cube + spot)
    moved = picture(0.6, cube + spot)
    make_frames(game, first, reordered, moved, startup=first, save_clock=True)
    pixels, times = light_run(pen, game, 4)

    def layers(times):
        return [tuple(map(int, re.search(r"shadow_faces (\d+) kept (\d+)", line).groups())) for line in times]

    assert layers(times) == [(7, 7), (7, 7), (7, 0), (7, 7)], times
    assert pixels[0] == pixels[1] and pixels[2] == pixels[3]
    assert sample(pixels[0], 160)[0] > 220 and sample(pixels[0], 160)[1] < 10
    assert sample(pixels[2], 256)[0] < 10 and sample(pixels[2], 256)[1] > 220

    # A moved lamp invalidates only its face, a new cube needs all six,
    # and resizing the depth array must invalidate the entire selection.
    spot[0] = 0.7
    changed = picture(0, spot + cube)
    cube[-1] += 1
    replaced = picture(0, spot + cube)
    header[150] = 64
    resized = picture(0, spot + cube)
    make_frames(game, changed, replaced, resized, startup=first, save_clock=True)
    pixels, times = light_run(pen, game, 4)
    assert layers(times) == [(7, 6), (7, 1), (7, 0), (7, 7)], times
    assert all(max(sample(p, 160)) < 10 for p in pixels)
    print("[PASS] local shadows follow lamp IDs, caster motion, reassignment and atlas resize")


def check_light_grid(tmp, pen):
    game = tmp / "local-grid"
    header = scene_packet(instance_assets(game), 1)[:266]
    header[20+14], header[36+10] = -1, -1
    (game / "assets/mesh.wgsl").write_text(BINDINGS + """
    struct Grid { size: vec4u, scale: vec4f, options: vec4f };
    @group(2) @binding(0) var<uniform> grid: Grid;
    @group(2) @binding(2) var<storage, read> cells: array<vec2u>;
    @group(2) @binding(3) var<storage, read> indices: array<u32>;
    @fragment fn fragment(@builtin(position) p: vec4f) -> @location(0) vec4f {
        let tile = vec2u(p.xy * grid.scale.xy);
        let z = u32(0.5*grid.scale.z + grid.scale.w);
        let r = cells[(z*grid.size.y + tile.y)*grid.size.x + tile.x];
        if (r.y == 0u) { return vec4f(0,0,0,1); }
        let last = lamps[indices[r.x+r.y-1u]];
        return vec4f(last.color.xy,select(0.0,1.0,r.y == 256u),1.0);
    }
    """)

    def picture(n, x):
        lamps = [[-0.5, 0, 0.5, .08, 1, 0, 0, 0, 0, -1, -1, -1, 0, i] for i in range(n)]
        lamps.append([x, 0, 0.5, .08, 0, 1, 0, 0, 0, -1, -1, -1, 0, n])
        header[168] = len(lamps)
        return [*header, 0, 0, *IDENTITY, *([0]*6), *(v for lamp in lamps for v in lamp)]

    first = picture(63, 0.5)
    many = picture(257, 0.5)
    moved = picture(257, 0)
    make_frames(game, first, many, moved, startup=first, save_clock=True)
    pixels, times = light_run(pen, game, 4)
    # Saturating the left tile cannot hide the 258th light in another tile.
    # Compare against the Rust renderer and require no writes on stable frames.
    uploads = [tuple(map(int, re.search(r"cluster_input (\d+) cluster_upload (\d+)", line).groups()))
               for line in times]
    assert uploads == [(27904, 0), (35872, 23808), (35872, 3500), (35872, 0)], times
    red, green, purple, black = (1, 0, 0), (0, 1, 0), (1, 0, 1), (0, 0, 0)
    colors = [[tuple(int(v > 200) for v in sample(p, x)) for x in (80, 160, 240)] for p in pixels]
    assert colors == [[red, black, green], [purple, black, green], [purple, green, black], [purple, green, black]], colors
    assert pixels[2] == pixels[3]
    print("[PASS] clustered lights, 64 to 258 lights, saturated tile, movement and unchanged uploads")
