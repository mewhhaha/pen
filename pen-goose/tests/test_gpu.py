"""Use actual WGSL and GPU readback, including on a headless Vulkan adapter."""
from pathlib import Path
from packed import check_instances
import struct
import subprocess
import tempfile

from mesh import check_diffusion, check_rays, check_indirect, check_particles, check_solids, check_reflections, check_depth_and_insets, check_mesh, check_transmission, check_post, check_lighting_layers, check_outdoors, check_decals, check_area_lights, check_oit, check_motion, check_render_scale, check_animation
from images import VERTEX, check_images, shot_pixels
from test_pen_goose import PEN_GOOSE, ensure_rust_guest_bundle, run


def check_programs(tmp, bundle):
    assets = bundle / "assets"
    shader = assets / "fill.wgsl"
    parts = assets / "parts"
    parts.mkdir()
    (parts / "color.wgsl").write_text("""
        #include "pen/transfer.wgsl"
        //#include "../value.wgsl"
        fn value() -> vec4f { return vec4f(srgb_encode(srgb_decode(rgb)),1); }
    """)
    (assets / "value.wgsl").write_text("const rgb = vec3f(0.6, 0.4, 0.8);")
    shader.write_text(VERTEX + """
        /* Hidden directives must stay dormant.
        //#include "../missing.wgsl"
        */
        //#include "parts/color.wgsl"
        #include "./value.wgsl" // loaded once
        @fragment fn fragment(c: Corner) -> @location(0) vec4f { return value(); }
    """)
    # Odd widths exercise the alignment of the device copy buffer. Two
    # captures exercise reusing a compiled pipeline on a new set of sprites.
    cmd = [PEN_GOOSE, "run", str(bundle), "--gpu", "--size", "321x240", "--shots", str(tmp),
           "--script", "shot=first wait=3 shot=second"]
    result = run(cmd)
    assert "shots=2" in result.stdout, result
    for name in ("first.png", "second.png"):
        raw = shot_pixels(tmp / name)
        begin = (321*40+90)*4
        assert tuple(raw[begin:begin+4]) == (153, 102, 204, 255)
    lint = [PEN_GOOSE, "check", "--game", str(bundle), "--gpu"]
    run(lint)
    shader.write_text("fn broken() -> f32 { return undefined_name; }")
    bad = run(lint, check=False)
    assert bad.returncode and "format: fill.wgsl" in bad.stderr, bad
    for code, reason in [
        ('#include "parts/../fill.wgsl"', "cycle"),
        ('//#include "../game.json"', "invalid WGSL include"),
        ('#include "pen/missing.wgsl"', "unknown engine shader"),
        ('@vertex fn vertex( {', "WebGPU"),
    ]:
        shader.write_text(code)
        error = run(cmd, check=False)
        assert error.returncode and reason in error.stderr, error
    print("[PASS] custom WGSL, shared modules, bad includes, shader diagnostics and padded rows")


def draw_scene(game, *args):
    return run([PEN_GOOSE, "run", str(game), "--gpu", "--size", "320x240", *args])


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/var/tmp") as tmp:
        tmp = Path(tmp)
        bundle = Path(ensure_rust_guest_bundle(tmp)[0])
        # Query the same adapter the player will use. An adapter with
        # no block compression must select the uncompressed fallback.
        query = struct.pack("<III", 6, 0x3fffffff, 0)
        answer = subprocess.check_output([Path(PEN_GOOSE).with_name("pen-gpu")], input=query)
        families, closed = struct.unpack("<II", answer)
        assert not closed and not (families & ~7)
        check_images(tmp, bundle, lambda game, shot: draw_scene(game, "--frames", "1", "--shot", str(shot)),
                     gpu=True, compression=bool(families), encoder=lambda src: run([PEN_GOOSE, "texture", str(src)]))
        check_programs(tmp, bundle)
        check_mesh(tmp, draw_scene)
        check_instances(tmp, draw_scene)
        check_depth_and_insets(tmp, draw_scene)
        check_transmission(tmp, draw_scene)
        check_post(tmp, draw_scene)
        check_diffusion(tmp, draw_scene)
        check_lighting_layers(tmp, draw_scene)
        check_outdoors(tmp, draw_scene)
        check_decals(tmp, draw_scene)
        check_area_lights(tmp, draw_scene)
        check_oit(tmp, draw_scene)
        check_motion(tmp, draw_scene)
        check_render_scale(tmp, draw_scene)
        check_rays(tmp, draw_scene)
        check_indirect(tmp, draw_scene)
        check_particles(tmp, draw_scene)
        check_solids(tmp, draw_scene)
        check_reflections(tmp, draw_scene)
        check_animation(tmp, draw_scene)
