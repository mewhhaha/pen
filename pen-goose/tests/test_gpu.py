"""Use actual WGSL and GPU readback, including on a headless Vulkan adapter."""
from pathlib import Path
from packed import check_instances, instance_recipe
from instances import check_frame_batches
from late_assets import check_late_assets, check_replaced_assets
from local_lights import check_light_grid, check_local_lights
from occlusion import check_occlusion, check_reversed_depth
from mesh_filters import check_mesh_filters
from material_panel import check_materials
from tool_pictures import check_tool_pictures
from viewport import check_viewport
from visual import check_visual_history
from hdr import check_hdr
import json
import os
import re
import struct
import zlib
import subprocess
import tempfile

from cameras import check_cameras
from mesh import ray_fixture, check_loose_clusters, check_cluster, check_detail, check_swarm, check_radiance, check_world, check_shapes, check_outlines, check_lines, check_diffusion, check_rays, check_indirect, check_particles, check_solids, check_reflections, check_depth_and_insets, check_mesh, check_transmission, check_post, check_lighting_layers, check_outdoors, check_decals, check_area_lights, check_oit, check_motion, check_render_scale, check_animation
from services import make_guest, recorded_events
from mesh import check_scene_sprites, check_filtering, check_material_views, moving_shadow, particle_fixture, world_fixture
from video import check_video
from images import VERTEX, check_images, shot_pixels
from test_pen_goose import PEN_GOOSE, ensure_rust_guest_bundle, run


def check_profile(tmp):
    game = tmp / "profile-rays"
    ray_fixture(game, reservoirs=True)
    args = [PEN_GOOSE, "run", game, "--gpu", "--headless", "--no-settle", "--size", "320x240",
            "--frames", "24", "--screenshot"]
    subprocess.run([*args, game / "plain.png"], check=True, capture_output=True)
    result = subprocess.run(
        [*args, game / "timed.png"], check=True, capture_output=True, text=True,
        env=dict(os.environ, PEN_PROFILE_WARMUP="4", PEN_PROFILE_FRAMES="20", PEN_TRACE_OUT=str(game / "trace.json")),
    )
    log = result.stderr
    assert "Frame (20 samples" in log and "Submission (20 samples" in log, log
    assert (game / "plain.png").read_bytes() == (game / "timed.png").read_bytes()
    trace = json.loads((game / "trace.json").read_text())
    frames = sorted(event["dur"] / 1000 for event in trace["traceEvents"] if event["name"] == "frame")
    assert len(frames) == 20
    median, p95 = re.search(r"^  total +([0-9.]+) / ([0-9.]+)", log, re.M).groups()
    assert abs(float(median) - frames[10]) < .001 and abs(float(p95) - frames[18]) < .001
    if "GPU timestamps unavailable" not in log:
        # The device reports the previous picture, omitting the warm-up reply.
        assert "GPU (19 samples" in log, log
        assert "  ray_trace " in log and "  denoise " in log and "  geometry " in log, log
    print("[PASS] frame percentiles, submission and GPU pass timings, unchanged ray-traced output")


def lightmap_jobs(tmp):
    # A two-triangle floor, a vertical red wall and a floating occluder.
    floor = [[-1, 0, -1], [-1, 0, 1], [1, 0, 1], [1, 0, -1]]
    quad = [[floor[i] for i in tri] for tri in ((0, 1, 2), (2, 3, 0))]
    wall = [[[-1,0,1], [-1,0,-1], [-1,1,-1]], [[-1,1,-1], [-1,1,1], [-1,0,1]]]
    blocker = {"triangles": quad, "bake_target": False,
               "transform": [0.35,0,0,0, 0,1,0,0, 0,0,0.35,0, 0,0.5,0,1]}
    (tmp / "room.json").write_text(json.dumps({
        "width": 64, "height": 48, "samples": 8, "sun_direction": [0,1,0],
        "instances": [{"triangles": quad}, {"triangles": wall, "albedo": [1,0,0]}, blocker]
    }))
    (tmp / "plane.mesh.json").write_text(json.dumps({
        "positions": floor, "indices": [0,1,2,2,3,0], "normals": [[0,1,0]]*4,
        "uvs1": [[0,0],[0,1],[1,1],[1,0]]
    }))
    (tmp / "plane.json").write_text(json.dumps({
        "instances": [{"mesh": "plane.mesh.json"}, blocker], "sun_direction": [0,1,0]
    }))


def check_lightmaps(tmp):
    lightmap_jobs(tmp)
    room = tmp / "baked"
    cmd = [PEN_GOOSE, "bake-lightmaps", str(tmp / "room.json"), "--out", str(room)]
    assert run(cmd + ["--size", "8"], check=False).returncode and not room.exists()
    run(cmd)
    job = json.loads((room / "lightmap_manifest.json").read_text())
    assert (job["width"], job["height"], job["chart_count"]) == (64, 48, 2)
    assert job["utilization"] == 0.3828125 and len(job["triangle_uv2"]) == 4
    first, second = job["triangle_uv2"][::2]
    assert max(u for u, v in first) < min(u for u, v in second)
    assert len(shot_pixels(room / job["directional"])) == 64*48*4

    # Authored UVs and a transformed non-target casting a shadow. Use an
    # odd width for padded GPU rows and force a second readback strip.
    plane = tmp / "plane.json"
    job = json.loads(plane.read_text())
    job.update(width=805, height=664)
    plane.write_text(json.dumps(job))
    out = tmp / "plane"
    run([PEN_GOOSE, "bake-lightmaps", str(plane), "--samples", "1", "--bounces", "1", "--out", str(out)])
    manifest = json.loads((out / "lightmap_manifest.json").read_text())
    assert manifest["triangle_uv2"] == [[[0,0],[0,1],[1,1]], [[1,1],[1,0],[0,0]]]
    assert manifest["samples"] == manifest["bounces"] == 1
    w, h = manifest["width"], manifest["height"]
    data = (out / manifest["shadowmask"]).read_bytes()
    assert data[24:26] == bytes([8, 0])
    offset, chunks = 8, []
    while offset < len(data):
        size, tag = struct.unpack_from(">I4s", data, offset)
        if tag == b"IDAT":
            chunks.append(data[offset+8:offset+8+size])
        offset += size+12
    pixels = zlib.decompress(b"".join(chunks))
    assert len(pixels) == (w+1)*h
    assert pixels[(h//2)*(w+1)+w//2+1] == 0 and pixels[-1] == 255

    hdr = (out / manifest["irradiance"]).read_bytes()
    assert hdr[:4] == b"\x76\x2f\x31\x01"
    directory = len(hdr) - h*(16+w*16)
    last, = struct.unpack_from("<Q", hdr, directory+(h-1)*8)
    assert struct.unpack_from("<II", hdr, last) == (h-1, w*16)
    assert struct.unpack_from("<f", hdr, last+8)[0] == 1
    assert all(v > 0 for v in struct.unpack_from("<3f", hdr, len(hdr)-12))
    print("[PASS] UV charts, authored UVs, streamed HDR scanlines and transformed sun blocker")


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


def check_ray_preferences(tmp):
    # Reuse the same ray grid through two changes in cache storage layout.
    # An existing profile can predate the two new settings.
    from mesh import make_frames, ray_fixture

    game = tmp / "ray-preferences"
    frame, _, _ = ray_fixture(game, reservoirs=True)
    data = game / "profile"
    data.mkdir()
    prefs = data / "preferences.json"
    prefs.write_text("[0.25]")
    frame[11] = 3
    plain = frame + [0.25, 0, 0]
    surface = frame + [0.25, 1, 0]
    make_frames(game, plain, surface, plain, startup=plain)
    recording = game / "switch.penrec"
    env = dict(os.environ, PEN_RAY_PREFERENCES="1", PEN_RAYDENOISER="0")
    env.pop("PEN_SURFELS", None)
    args = [PEN_GOOSE, "run", game, "--gpu", "--headless", "--size", "160x120",
            "--data", data, "--record-input", recording, "--shots", game]
    result = subprocess.run([*args, "--script", "shot=a shot=b shot=c"], env=env,
                            capture_output=True, text=True, check=True)
    assert "Gaussian surface cache enabled" in result.stderr, result.stderr
    assert "surfels=0 neural=0" in result.stderr, result.stderr
    assert json.loads(prefs.read_text()) == [0.25, 0, 0]
    events = {int(e[1]): e[2] for e in next(recorded_events(recording)) if e[0] == 10}
    assert [events[i] for i in range(3)] == [0.25, 0, 0] and events[3] in (1, 2), events
    print("[PASS] live ray preference changes, cache resize, preserved profile and capability event")


def check_shadow_motion(tmp, hardware):
    expected = {}
    samples = []
    for mode in ([True, False] if hardware else [False]):
        for late in (False, True):
            game = tmp / f"placements-{mode}-{late}"
            moving_shadow(game, late_mesh=late)
            result = subprocess.run(
                [PEN_GOOSE, "run", game, "--gpu", "--headless", "--size", "320x240",
                 "--script", "shot=a shot=b shot=c wait=10 shot=d", "--shots", game],
                env=dict(os.environ, PEN_GPU_SURFACE_LOG="1", PEN_GPU_RAY_QUERY=str(int(mode))),
                capture_output=True, text=True, check=True,
            )
            builds = re.search(r"blas=(\d+) tlas=(\d+)", result.stderr)
            assert builds, result.stderr
            # The 11 stationary frames at the end must reuse the structure.
            bottom, top = map(int, builds.groups())
            if mode:
                assert bottom == 1 + late and bottom < top < 7, (bottom, top)
            else:
                assert bottom == top == 0
            pixels = [shot_pixels(game / (name + ".png")) for name in "abcd"]
            left, right = (4 * (120 * 320 + x) for x in (160, 232))
            assert pixels == expected.setdefault(mode, pixels)
            a, b, c, d = pixels
            assert a[left] < 30 and a[right] > 80
            assert b[left] > a[left] and b[right] < 30
            assert c[right] > b[right] and d[right] > 75 and d[left] > 75
            samples.append([(pic[left], pic[right]) for pic in pixels])
    assert samples[0] == samples[-1], samples
    print("[PASS] moving and removed shadow casters, late mesh growth, stationary reuse" +
          (" and hardware/compute agreement" if hardware else ""))


def check_failed_materials(tmp):
    # A rejected material keeps its catalog index. Its shader and texture
    # never enter the load queue. A world atlas uses white in its place.
    for name, fixture, changed, count in (
        ("world", world_fixture, ["mesh"], 4),
        ("trails", particle_fixture, ["mesh", "sheet"], 5),
    ):
        game = tmp / f"bad-{name}"
        fixture(game, 4)
        for key in changed:
            path = game / f"assets/{key}.material.json"
            mat = json.loads(path.read_text())
            del mat["color"]
            path.write_text(json.dumps(mat))
        draw_scene(game, "--frames", "2", "--shot", str(game/"image.png"),
                   "--record-input", str(game/"session.penrec"))
        events = next(iter(recorded_events(game/"session.penrec")))
        assert sum(event[0] == 8 for event in events) == count
        image = shot_pixels(game/"image.png")
        if name == "world":
            assert image[(30*320+35)*4:][:3] == bytes([255]*3)
            assert image[(120*320+160)*4:][:3] == bytes(3)
        else:
            assert image == bytes([0, 0, 0, 255]) * (320*240)
    print("[PASS] failed material dependencies, white atlas fallback and skipped particles and ribbons")


def check_pipeline_workers():
    def words(*values):
        return struct.pack(f"<{len(values)}I", *values)

    def trial(entry):
        # A valid shader with a missing entry point fails during pipeline
        # creation. Replace pending registers and drop the shader immediately.
        wgsl = b"@compute @workgroup_size(1) fn main() {}"
        body = words(4, 1, len(wgsl)) + wgsl
        for i in range(40):
            name = entry if i == 3 else b"main"
            body += words(9, 2 + i % 8, 1, len(name)) + name + words(0)
        body += words(10, 1, 28)
        return words(6, 0x80000000 | len(body)) + body

    device = Path(PEN_GOOSE).with_name("pen-gpu")
    stream = trial(b"main") + trial(b"missing") + trial(b"main") + words(0)
    for workers in ("0", "3"):
        result = subprocess.run([device], input=stream, capture_output=True, timeout=60,
                                env=dict(os.environ, PEN_GPU_WORKERS=workers))
        assert result.returncode == 0 and result.stdout == words(1, 0, 1, 0), result
    print("[PASS] serial and parallel pipeline replacement, failed entry and recovery")


def check_device_assets():
    def words(*values):
        return struct.pack(f"<{len(values)}I", *values)

    def mesh(recipe):
        raw = json.dumps(recipe).encode()
        return words(6, 0x3ffffff9, len(raw)) + raw

    def stage(raw):
        return words(0x3ffffffa, len(raw)) + raw

    spec = instance_recipe({})["instances"]["recipe"]
    commands = mesh({**spec, "random_draws": 0}) + mesh(spec)
    # A bad first chunk leaves the device draining the trial. It still
    # owes a reply to each image query before it can read the last chunk.
    rgba = bytes([29, 45, 93, 140, 55, 24, 10, 11])
    data = zlib.compress(rgba)
    image = b"GTEX" + bytes([2, 4, 0, 1]) + words(2, 1, len(data)) + data
    commands += words(6, 0xc0000004, 999) + stage(image) + stage(image[:-1]) + words(4, 28)
    # Stage pixels for a fresh preview and read the actual GPU texture.
    texture = words(2, 1, 2, 1, 1, 1, 1, 22, 3, 2)
    copy = words(39, 1, 25, 1, 2, 1)
    commands += words(6, 0x60000000 | len(texture)) + texture + stage(image) + words(len(copy)) + copy
    # The next trial has its own registrations and no staged image.
    commands += words(6, 0x80000000 | (len(texture)+len(copy))) + texture + copy + words(0)
    reply = subprocess.check_output([Path(PEN_GOOSE).with_name("pen-gpu")], input=commands, timeout=30)
    assert reply[:8] == words(0, 160), reply[:8]
    records = struct.unpack_from("<40f", reply, 8)
    assert records[:2] == (-0.5, 0.25) and records[20:22] == (0.5, 0.75)
    meta = words(2, 1, 4, 0, 1, 1, 0)
    assert reply[168:] == meta + bytes(28) + words(0) + meta + words(len(rgba)) + rgba + words(0, 0), reply[168:]
    print("[PASS] instance expansion, rejected trial drain, image staging, GPU bytes and frame isolation")


def check_offscreen_overlap(tmp, pen, bundle, features, budget):
    def words(*values):
        return struct.pack(f"<{len(values)}I", *values)

    # The guest and device share a reply pipe. Interpose a query before
    # collecting each frame. Even failure must wait for collection.
    submit = words(6, 0x3ffffff0, 4)
    query = words(6, 0x3fffffff)
    collect = words(6, 0x3fffffef)
    commands = b"".join(submit + words(op) + query + collect for op in (28, 999))
    reply = subprocess.check_output([pen.with_name("pen-gpu")], input=commands + words(0), timeout=30)
    assert reply == words(features, budget, 1, features, budget, 0, 0), reply

    # The guest changes a preference on tick three (after validation and
    # two live ticks). Only publish it once tick two has succeeded. A later
    # device failure must still leave that accepted preference on disk.
    game = tmp / "queued"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    make_guest(game, [], preferences=[123], live_tick="""
        (if (i32.lt_u (local.get $frames) (i32.const 4))
          (then (local.set $reply (i32.const 16384))))""")
    for failed in (2, 3):
        data = tmp / f"failure-{failed}"
        # The device reports its adapter and its limits before the first
        # submission. Keep those replies separate from the frame results.
        adapter = b"Fake adapter (Vulkan)"
        startup = words(len(adapter)) + adapter + words(0x04000000, budget)
        result = subprocess.run(
            [pen.with_name("pen-bin"), "--allow-env", "PEN_GPU_PIPE", "--allow-files", tmp, "--",
             "run", game, "--gpu", "--headless", "--no-settle", "--overlap", "--frames", "5",
             "--size", "160x120", "--data", data],
            env=dict(os.environ, PEN_GPU_PIPE="1"),
            input=startup + words(*([1] * (failed - 1)), 0),
            capture_output=True, timeout=30,
        )
        assert b"GPU: " + adapter in result.stderr, result.stderr
        assert result.returncode == 1 and f"submission failed for frame {failed}".encode() in result.stderr, result.stderr
        assert result.stdout.endswith(collect) and result.stdout.count(collect) == failed - 1
        saved = data / "preferences.json"
        if failed == 2:
            assert not saved.exists()
        else:
            assert json.loads(saved.read_text()) == [123]

    modes = ["serial", "overlap", "replay"]
    if pen.with_name("pen-guest").is_file():
        modes.append("aot")
    for mode in modes:
        dest = tmp / mode
        dest.mkdir()
        cmd = [pen, "run", bundle, "--gpu", "--headless", "--no-settle", "--size", "160x120",
               "--data", dest / "data", "--shots", dest, "--shot", dest / "last.png",
               "--record-input", dest / "session.penrec", "--trace", dest / "session.trace"]
        if mode != "serial":
            cmd.append("--overlap")
        if mode == "aot":
            cmd.append("--aot")
        if mode == "replay":
            cmd.extend(["--replay", tmp / "overlap/session.penrec"])
        else:
            cmd.extend(["--script", "down=ArrowRight wait=20 shot=before wait=20 rewind=20 "
                        f"shot=rewound resume save={dest}/quick wait=10 load={dest}/quick wait=3 quit"])
        result = subprocess.run(cmd, check=True, text=True, capture_output=True, timeout=60,
                                env=dict(os.environ, PEN_GPU_SURFACE_LOG="1", PEN_FRAME_TIMES="1",
                                         PEN_GPU_TIMES="1"))
        count = re.search(r"queued=(\d+)", result.stderr)
        assert count and (int(count[1]) > 0) == (mode in ("overlap", "aot")), result.stderr
        if mode == "aot":
            spans = re.findall(r"^frame \d+: guest ([\d.]+) wait ([\d.]+)", result.stderr, re.M)
            assert any(float(guest) > float(wait) for guest, wait in spans), result.stderr
        times = [int(n) for n in re.findall(r"^gpu at (\d+):", result.stderr, re.M)]
        frames = int(re.search(r"frames=(\d+)", result.stdout)[1])
        assert len(times) >= frames > 0 and times == list(range(1, len(times) + 1)), times
    for name in ("before.png", "rewound.png", "quick", "last.png", "session.trace", "session.penrec"):
        reference = (tmp / "serial" / name).read_bytes()
        for mode in ("overlap", "aot"):
            if mode in modes:
                assert reference == (tmp / mode / name).read_bytes(), (mode, name)
        if name in ("last.png", "session.penrec"):
            assert reference == (tmp / "replay" / name).read_bytes(), name
    print("[PASS] deferred GPU success and failure, timed headless overlap, saves, rewind and replay")


def check_shader_backtrace():
    def shader(text):
        return struct.pack("<III", 6, 0x3ffffffe, len(text)) + text

    # A rejected hot reload must leave the device able to check its replacement.
    commands = shader(b"fn broken( {") + shader(b"@compute @workgroup_size(1) fn main() {}") + bytes(4)
    for enabled in (False, True):
        env = os.environ.copy()
        env.pop("PEN_GPU_BACKTRACE", None)
        if enabled:
            env["PEN_GPU_BACKTRACE"] = "1"
        result = subprocess.run([Path(PEN_GOOSE).with_name("pen-gpu")], env=env, input=commands,
                                capture_output=True, check=True, timeout=30)
        assert struct.unpack("<III", result.stdout) == (0, 1, 0)
        assert b"wgpuDeviceCreateShaderModule" in result.stderr, result.stderr
        assert (b"GPU backtrace" in result.stderr) == enabled, result.stderr
        assert (b"pen_gpu_error+" in result.stderr) == enabled, result.stderr
    print("[PASS] optional native GPU validation stack and shader recovery")


def check_offline_wgsl(tmp, pen):
    from ctypes import CDLL
    library = CDLL(str(Path(pen).with_name("libwgpu_native.so")))
    if not hasattr(library, "wgpuExtDeviceCreatePipelineCache"):
        return  # The unmodified release has no adapter-independent validator.
    project = tmp / "offline-check"
    assets = project / "src/assets"
    assets.mkdir(parents=True)
    (project / "pen.json").write_text(json.dumps({
        "game": {"name": "offline", "title": "Offline", "players": 1},
        "assets": {"lints": {"allow": {"unused": ["**"]}}},
    }))
    (project / "src/main.sq").touch()
    materials = ["a.material.json", "b.material.json"]
    (assets / "catalog.json").write_text(json.dumps(dict(meshes=[], materials=materials, sounds=[])))
    for name in materials:
        (assets / name).write_text(json.dumps(dict(
            shader="z.wgsl", color=[1, 1, 1, 1], lighting="lit")))
    (assets / "z.wgsl").write_text('#include "part.wgsl"\n')
    (assets / "part.wgsl").write_text("fn sample_value() -> f32 { return not_in_scope; }")
    (assets / "a.wgsl").write_text("fn read(v: vec3f) -> f32 { return v.w; }")
    (assets / "b.wgsl").write_text("fn pick(x: bool) -> f32 { if x { return 1.; } }")
    (assets / "f16.wgsl").write_text("enable f16; fn test(x: f16) -> f16 { return x; }")

    def lint():
        return subprocess.run([pen, "check", "--project", project, "--assets-only"],
                              capture_output=True, text=True, timeout=20,
                              env=dict(os.environ, VK_DRIVER_FILES="/nonexistent"))

    result = lint()
    assert result.returncode == 1, result
    assert re.findall(r"^assets: error: format: ([^:]+)", result.stderr, re.MULTILINE) == [
        "a.wgsl", "b.wgsl", "z.wgsl"], result.stderr
    for text in ("invalid field accessor", "not_in_scope", "wgsl:1:"):
        assert text in result.stderr, result.stderr
    (assets / "a.wgsl").write_text("fn read(v: vec3f) -> f32 { return v.z; }")
    (assets / "b.wgsl").write_text("fn pick(x: bool) -> f32 { return select(0., 1., x); }")
    (assets / "part.wgsl").write_text("fn sample_value() -> f32 { return 0.; }")
    result = lint()
    assert result.returncode == 0, result
    print("[PASS] offline WGSL validation, expanded source, diagnostic order and recovery")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/var/tmp") as tmp:
        tmp = Path(tmp)
        bundle = Path(ensure_rust_guest_bundle(tmp)[0])
        check_profile(tmp)
        check_offline_wgsl(tmp, PEN_GOOSE)
        check_hdr(tmp, PEN_GOOSE, bundle)
        # Observe both device setup and the accepted first picture over
        # the same command pipe as ordinary drawing.
        phases = ["program loaded", "GPU adapter found", "GPU device open", "GPU ready",
                  "game's first frame", "first complete frame", "settled"]
        # These runs share an isolated user cache. The release library
        # and adapters without a pipeline cache still run the same draws.
        cache = tmp / "user-cache"
        pipelines = cache / "pen/pipelines"
        for settle in (True, False):
            result = subprocess.run(
                [PEN_GOOSE, "run", bundle, "--gpu", "--headless", "--frames", "3", "--size", "320x240",
                 "--settle" if settle else "--no-settle", "--shot", Path(tmp) / "boot.png"],
                env=dict(os.environ, PEN_STARTUP="1", XDG_CACHE_HOME=str(cache)), text=True, capture_output=True, check=True,
            )
            marks = re.findall(r"^startup: (.+) at (\d+) ms$", result.stderr, re.MULTILINE)
            assert [name for name, _ in marks] == (phases if settle else phases[:-1]), result.stderr
            times = [int(ms) for _, ms in marks]
            assert times == sorted(times), result.stderr
        print("[PASS] startup phases through first picture with and without settling")
        if pipelines.exists():
            # After a cold run and a warm run, interrupt a hypothetical
            # old writer. A stale header must be replaced on normal exit.
            saved, = pipelines.iterdir()
            assert re.fullmatch(r"wgpu_pipeline_cache_vulkan_[0-9]+_[0-9]+", saved.name)
            assert saved.stat().st_size > 16
            saved.write_bytes(b"truncated")

        # Profiling submits each frame, but only the final screenshot
        # should cross the GPU device pipe. Compare with the untimed run.
        timed = tmp / "timed.png"
        result = subprocess.run(
            [PEN_GOOSE, "run", bundle, "--gpu", "--headless", "--frames", "3", "--size", "320x240",
             "--no-settle", "--screenshot", timed],
            env=dict(os.environ, PEN_FRAME_TIMES="1", PEN_GPU_SURFACE_LOG="1", XDG_CACHE_HOME=str(cache)),
            text=True, capture_output=True, check=True,
        )
        assert "readbacks=1 " in result.stderr and result.stderr.count("frame ") >= 3, result.stderr
        assert timed.read_bytes() == (tmp / "boot.png").read_bytes()
        if pipelines.exists():
            assert list(pipelines.iterdir()) == [saved] and saved.stat().st_size > 16
            print("[PASS] Vulkan pipeline cache, warm startup and recovery from truncated data")
        print("[PASS] profiled final screenshot reads back only the last picture")
        check_shader_backtrace()
        # Query the same adapter the player will use. An adapter with
        # no block compression must select the uncompressed fallback.
        query = struct.pack("<III", 6, 0x3fffffff, 0)
        answer = subprocess.check_output([Path(PEN_GOOSE).with_name("pen-gpu")], input=query)
        features, budget, closed = struct.unpack("<III", answer)
        assert 64 <= budget <= 128 * 1024 * 1024
        assert not closed and not (features & ~0xDD000007)
        assert features & 0x1D000000 == 0x1D000000
        check_pipeline_workers()
        check_device_assets()
        check_offscreen_overlap(tmp, Path(PEN_GOOSE), bundle, features, budget)
        check_replaced_assets(PEN_GOOSE)
        check_late_assets(PEN_GOOSE, tmp)
        families = features & 7
        multi_draw = bool(features & 0x80000000)
        query = struct.pack("<III", 6, 0x3ffffffd, 0)
        answer = subprocess.check_output([Path(PEN_GOOSE).with_name("pen-gpu")], input=query)
        length, = struct.unpack("<I", answer[:4])
        assert length == len(answer)-8 and answer[4:-4].decode().endswith(" (Vulkan)"), answer
        if b"llvmpipe" in answer:
            # The Linux CI adapter is Mesa's software Vulkan device. The
            # software flag must still start WebGPU, including offscreen.
            software = tmp / "software = adapter.png"
            result = subprocess.run(
                [PEN_GOOSE, "run", bundle, "--software", "--headless", "--frames=3",
                 "--size=320x240", "--no-settle", f"--shot={software}"],
                env=dict(os.environ, PEN_STARTUP="1"), text=True, capture_output=True, check=True,
            )
            assert "GPU device open" in result.stderr and software.read_bytes() == (tmp / "boot.png").read_bytes()
            print("[PASS] software Vulkan adapter and inline options")
        for invalid in ("0", "-1", "nan", "1e90"):
            result = run([PEN_GOOSE, "run", str(bundle), "--gpu", "--frame-budget", invalid], check=False)
            assert result.returncode and "positive number of milliseconds" in result.stderr, result
        check_images(tmp, bundle, lambda game, shot: draw_scene(game, "--frames", "1", "--shot", str(shot)),
                     gpu=True, compression=bool(families), encoder=lambda src: run([PEN_GOOSE, "texture", str(src)]))
        check_video(tmp, draw_scene)
        check_programs(tmp, bundle)
        check_lightmaps(tmp)
        check_mesh(tmp, draw_scene)
        check_filtering(tmp, draw_scene)
        check_material_views(tmp, draw_scene)
        check_instances(tmp, draw_scene)
        check_frame_batches(tmp, PEN_GOOSE)
        check_local_lights(tmp, PEN_GOOSE)
        check_light_grid(tmp, PEN_GOOSE)
        check_occlusion(tmp, PEN_GOOSE)
        check_reversed_depth(tmp, PEN_GOOSE)
        check_mesh_filters(tmp, draw_scene)
        check_tool_pictures(PEN_GOOSE, tmp, "--gpu")
        if Path(PEN_GOOSE).with_name("pen-socket").is_file():
            check_materials(PEN_GOOSE, tmp, "--gpu")
        check_cameras(tmp, PEN_GOOSE)
        check_depth_and_insets(tmp, draw_scene)
        check_transmission(tmp, draw_scene)
        check_post(tmp, draw_scene)
        check_lines(tmp, draw_scene)
        check_outlines(tmp, draw_scene)
        check_viewport(PEN_GOOSE, tmp)
        check_shapes(tmp, draw_scene)
        check_failed_materials(tmp)
        check_world(tmp, draw_scene)
        check_radiance(tmp, draw_scene)
        check_swarm(tmp, draw_scene)
        check_detail(tmp, draw_scene)
        check_cluster(tmp, draw_scene)
        check_loose_clusters(tmp, PEN_GOOSE, multi_draw)
        check_diffusion(tmp, draw_scene)
        check_lighting_layers(tmp, draw_scene)
        check_outdoors(tmp, draw_scene)
        check_decals(tmp, draw_scene)
        check_area_lights(tmp, draw_scene)
        check_oit(tmp, draw_scene)
        check_motion(tmp, draw_scene)
        check_visual_history(PEN_GOOSE, tmp)
        check_scene_sprites(tmp, draw_scene)
        check_render_scale(tmp, draw_scene)
        check_shadow_motion(tmp, bool(features & 0x40000000))
        check_rays(tmp, draw_scene)
        check_ray_preferences(tmp)
        check_indirect(tmp, draw_scene, PEN_GOOSE)
        check_particles(tmp, draw_scene)
        check_solids(tmp, draw_scene)
        check_reflections(tmp, draw_scene)
        check_animation(tmp, draw_scene)
