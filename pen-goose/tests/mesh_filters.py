"""HDR filters on mesh geometry must see the preceding filter's result."""

import json

from mesh import IDENTITY, make_frames, scale_fixture, scene_packet, shot_pixels


def mesh_filter_fixture(game, samples):
    picture = scale_fixture(game)
    assets = game / "assets"
    path = assets / "filter.material.json"
    path.write_text(json.dumps({**json.loads(path.read_text()), "blend": True}))
    vertex = """
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
          return vec4f(p.xy,DEPTH,1.0);
        }
    """
    (assets / "mesh.wgsl").write_text(
        vertex.replace("DEPTH", "0.5")
        + """
        @fragment fn fragment() -> @location(0) vec4f { return vec4f(0.75,0,0,1); }
    """
    )
    (assets / "filter.wgsl").write_text(
        vertex.replace("DEPTH", "0.25")
        + """
        @group(0) @binding(14) var opaque_color: texture_2d<f32>;
        @group(0) @binding(15) var opaque_depth: texture_2d<f32>;
        @group(1) @binding(0) var<uniform> draw: array<vec4f,11>;
        @fragment fn fragment(@builtin(position) p: vec4f) -> @location(0) vec4f {
          let xy = vec2i(p.xy);
          let pixel = textureLoad(opaque_color, xy, 0);
          if draw[10].x < 0.5 { return vec4f(0,pixel.r,0,1); }
          let depth = textureLoad(opaque_depth, xy, 0).r;
          return vec4f(0,0,select(0.0,pixel.g,abs(depth-0.5)<0.001),1);
        }
    """
    )

    def packet(reverse):
        result = scene_packet(picture, samples)
        result[3] = 3
        # The shader emits a full-screen quad. Reverse the depth sort
        # relative to the packet order and keep the original opaque depth.
        for i in range(2):
            model = IDENTITY.copy()
            model[14] = 1 - 2 * i
            result.extend([0, 1, *model, 4, abs(i - int(reverse)), 0, 0, 0, 0])
        return result

    a, b = packet(False), packet(True)
    make_frames(game, a, b, a, startup=a, save_clock=True)


def check_mesh_filters(tmp, run):
    for samples in (1, 4):
        game = tmp / f"mesh-filters-{samples}"
        mesh_filter_fixture(game, samples)
        run(game, "--shots", str(game), "--script", "shot=a shot=b shot=c")
        for letter in "abc":
            data = shot_pixels(game / (letter + ".png"))
            start = (120 * 320 + 160) * 4
            r, g, b = data[start : start + 3]
            assert max(r, g) < 5 and (b < 5 if letter == "b" else b > 150), (samples, letter, r, g, b)
    print("[PASS] mesh scene filters read prior HDR color in packet order at 1× and 4× MSAA")
