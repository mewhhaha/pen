"""Frame batching must preserve instance attributes and cull each view separately."""

import json
import os
import re
import subprocess
from pathlib import Path

from mesh import IDENTITY, MESH, make_frames, scale_fixture, scene_packet, shot_pixels


def instance_assets(game):
    picture = scale_fixture(game)
    assets = game / "assets"
    path = assets / "quad.mesh.json"
    quad = json.loads(path.read_text())
    for key in ("skeleton", "skin", "joints", "weights"):
        del quad[key]
    path.write_text(json.dumps(quad))
    (assets / "mesh.wgsl").write_text("""
    const bounds_margin: f32 = 0.0;
    struct V {
        @builtin(position) position: vec4f,
        @location(0) color: vec4f,
    }
    @vertex fn vertex(@location(0) p: vec3f) -> V {
        return V(vec4f(p,1.0),vec4f(0,0,1,1));
    }
    @vertex fn vertex_instanced(@location(0) p: vec3f,
        @location(3) a: vec4f, @location(4) b: vec4f, @location(5) c: vec4f,
        @location(6) d: vec4f, @location(7) tint: vec4f) -> V {
        return V(mat4x4f(a,b,c,d)*vec4f(p,1.0), tint);
    }
    @fragment fn fragment(input: V) -> @location(0) vec4f { return input.color; }
    """)
    return picture


def instance_fixture(game, count=3):
    header = scene_packet(instance_assets(game), 1)[:266]
    header[3] = count
    header[128:144] = IDENTITY
    header[140] = -4
    header[144] = 32
    header[169] = 1

    def frame(swap):
        lanes = header.copy()
        for i in range(count):
            transform = IDENTITY.copy()
            transform[0] = transform[5] = transform[10] = 0.25
            transform[12] = (-0.5, 0.5)[i] if i < 2 else 4 * i - 4
            red = int((i == 0) != swap)
            lanes.extend([0, 0, *transform, 4, red, 1 - red, 0, 1, 0])
        return [*lanes, *IDENTITY, 0.1, 3]

    first = frame(False)
    make_frames(game, first, frame(True), first, startup=first, save_clock=True)


def check_frame_batches(tmp, pen):
    for count in (3, 35):
        game = Path(tmp) / f"frame-batches-{count}"
        instance_fixture(game, count)
        check_counts(game, pen, count)
    print("[PASS] direct and indirect batches, independent shadow culling and resident transforms")
    check_sparse_updates(tmp, pen)
    check_material_batches(tmp, pen)
    check_shadow_bundles(tmp, pen)


def check_sparse_updates(tmp, pen):
    # Two groups of 35 on the GPU. Change the first and last immediate
    # records plus the final retained record, then repeat the same update.
    game = Path(tmp) / "sparse-instances"
    header = scene_packet(instance_assets(game), 1)[:266]
    header[3] = 35

    def pose(x, y=0):
        model = IDENTITY.copy()
        model[0] = model[5] = model[10] = 0.18
        model[12:14] = x, y
        return model

    def frame(y):
        lanes = header.copy()
        reset = y == 0
        lanes[176:181] = [1, int(reset), 0, 35 if reset else 1, 0]
        for i in range(35):
            x = -0.5 if i == 0 else 0.5 if i == 34 else i + 4
            red = int(i == 34 and y <= 0)
            lanes.extend([0, 0, *pose(x, y if i == 0 else 0), 4, red, 1 - red, 0, 1, 0])
        for i in range(35) if reset else [34]:
            model = pose(0, -y) if i == 34 else pose(i + 4)
            lanes.extend([i + 1, 0, i, 0, 0, *model, 4, 0, 0, 1, 1])
        return lanes

    first = frame(0)
    make_frames(game, first, frame(0.5), frame(-0.5), startup=first, save_clock=True)
    result = subprocess.run(
        [pen, "run", "--game", game, "--gpu", "--headless", "--size", "320x240",
         "--shots", game, "--script", "shot=a shot=b shot=c shot=d"],
        text=True, capture_output=True, check=True, env=dict(os.environ, PEN_FRAME_TIMES="1"),
    )
    writes = re.findall(r"^frame \d+: .* ms uploads (\d+) (\d+) fields", result.stderr, re.MULTILINE)
    assert writes[-4:] == [("5600", "2"), ("240", "3"), ("240", "3"), ("0", "0")], result.stderr
    for name, y in zip("abcd", (120, 60, 180, 180)):
        pixels = shot_pixels(game / (name + ".png"))
        for x, row, channel in [(80, y, 1), (160, 240 - y, 2), (240, 120, int(name == "b"))]:
            pos = (row * 320 + x) * 4
            color = pixels[pos : pos + 3]
            assert color[channel] > 150 and sum(color) - color[channel] < 10, (name, x, row, color)
    print("[PASS] sparse transform and tint updates in simultaneous retained and immediate GPU batches")


def material_batches(game):
    picture = instance_assets(game)
    assets = game / "assets"
    # Same shader, different instance defaults. A change to the material
    # surface is significant even when this particular shader ignores it.
    colors = [[1, 0, 0, 1], [0, 1, 0, 1], [0, 0, 1, 1]]
    names = []
    for i, tint in enumerate(colors):
        material = dict(shader="mesh.wgsl", lighting="unlit", color=[1, 1, 1, 1],
                        instanceParameters=tint)
        if i == 2:
            material["surface"] = {"clearcoat": 0.3}
        names.append(f"{i}.material.json")
        (assets / names[-1]).write_text(json.dumps(material))
    (assets / "catalog.json").write_text(json.dumps({
        "meshes": ["quad.mesh.json"], "materials": names, "sounds": [],
    }))

    def pose(x):
        model = IDENTITY.copy()
        model[0] = model[5] = model[10] = 0.19
        model[12] = x
        return model

    def packet(resident):
        p = picture(1, 1, 0)[:266]
        p[3] = 2 if resident else 3
        p[176:181] = [1, 1, 0, resident, 0]
        if not resident:
            p.extend([0, 0, *pose(-0.5), 0, 0, 0, 0, 0, 0])
        if resident == 32:
            # A matching material cannot extend a fixed GPU allocation.
            p.extend([0, 0, *pose(0), 4, *colors[1], 0])
        else:
            p.extend([0, 1, *pose(0), 0, 0, 0, 0, 0, 0])
        p.extend([0, 2, *pose(0.5), 0, 0, 0, 0, 0, 0])
        for i in range(resident):
            p.extend([i + 1, 0, i, 0, 0, *pose(-0.5 if i == 0 else i + 3), 0, 0, 0, 0, 0])
        return p

    make_frames(game, packet(0), packet(1), packet(32), startup=packet(0), save_clock=True)


def check_material_batches(tmp, pen):
    game = Path(tmp) / "material-batches"
    material_batches(game)
    result = subprocess.run(
        [pen, "run", "--game", game, "--gpu", "--headless", "--size", "320x240",
         "--shots", game, "--script", "shot=a shot=b shot=c"],
        text=True, capture_output=True, env=dict(os.environ, PEN_GPU_TIMES="1"), check=True,
    )
    counts = re.findall(r"draws (\d+) instanced (\d+).* gpu_instances (\d+)", result.stderr)
    assert counts[-3:] == [("2", "2", "0"), ("3", "3", "0"), ("3", "3", "32")], result.stderr
    for name in "abc":
        data = shot_pixels(game / (name + ".png"))
        for channel, x in enumerate([80, 160, 240]):
            start = (120 * 320 + x) * 4
            pixel = data[start:start + 3]
            assert pixel[channel] > 150 and sum(pixel) - pixel[channel] < 10, (name, x, pixel)
    print("[PASS] per-material instance colors, surface changes and retained GPU slots")


def check_counts(game, pen, count):
    result = subprocess.run(
        [
            pen,
            "run",
            "--game",
            game,
            "--gpu",
            "--size",
            "320x240",
            "--shots",
            game,
            "--script",
            "shot=a shot=b shot=c shot=d",
        ],
        text=True,
        capture_output=True,
        env=dict(os.environ, PEN_GPU_TIMES="1", PEN_FRAME_TIMES="1"),
        check=True,
    )
    writes = re.findall(r"^frame \d+: .* ms uploads (\d+) (\d+) fields 0 0 0$", result.stderr, re.MULTILINE)
    assert len(writes) >= 4 and any(int(size) and int(calls) for size, calls in writes), result.stderr
    submissions = re.findall(
        r"^submission (\d+): setup [\d.]+ batches [\d.]+ items [\d.]+ resources [\d.]+ "
        r"encode ([\d.]+) finish ([\d.]+) submit ([\d.]+) ms shadow_reused 0 shadow_recorded 0$",
        result.stderr, re.MULTILINE,
    )
    assert [row[0] for row in submissions] == [str(i + 1) for i in range(len(writes))], result.stderr
    assert all(any(float(row[i]) > 0 for row in submissions) for i in (1, 2, 3)), result.stderr
    # Match the counters by name. Additional diagnostics can occur between
    # draw counts, shadow reach and per-buffer upload sizes.
    samples = []
    for line in result.stderr.splitlines():
        if line.startswith("gpu at "):
            words = line.split(": ", 1)[1].split(" recent_ms ")[0].split()
            samples.append(dict(zip(words[::2], words[1::2], strict=True)))
    assert len(samples) == len(writes), result.stderr
    if count == 3:
        expected = dict(draws=1, instanced=1, instances=2, triangles=4, shadow_faces=0,
                        kept=0, culled=1, shadow_culled=2)
        for sample in samples:
            assert {key: int(sample[key]) for key in expected} == expected, sample
    else:
        for sample in samples:
            assert int(sample["gpu_instances"]) == 35 and int(sample["cull_input"]) == 2536, sample
        assert int(samples[-1]["cull_upload"]) == int(samples[-1]["instance_upload"]) == 0, samples
        assert any(int(sample["instance_upload"]) > 0 for sample in samples), samples
    for name, red, green in [("a", 80, 240), ("b", 240, 80), ("c", 80, 240), ("d", 80, 240)]:
        data = shot_pixels(game / (name + ".png"))
        for x, channel in [(red, 0), (green, 1)]:
            start = (120 * 320 + x) * 4
            assert data[start + channel] > 150 and data[start + 1 - channel] < 10, data[start : start + 4]


def check_shadow_bundles(tmp, pen):
    # Both palette buffers become resident. Vary visibility and bone
    # translations, then repeat identical commands with fresh transforms.
    game = Path(tmp) / "shadow-replay"
    picture = scale_fixture(game)
    shader = game / "assets/mesh.wgsl"
    shader.write_text(MESH.split("@fragment")[0] + """
        @fragment fn fragment() -> @location(0) vec4f { return vec4f(0,1,0,1); }
    """)
    header = scene_packet(picture, 1)[:266]
    header[128:144] = IDENTITY
    header[144], header[169], header[235] = 128, 1, 1

    def frame(count, shift):
        lanes = header.copy()
        lanes[3] = count
        for i in range(count):
            transform = IDENTITY.copy()
            transform[0] = transform[5] = 0.125
            if i:
                transform[12] = (i % 8 - 3.5) * 0.23
                transform[13] = 0.45 + (i // 8) * 0.2
            lanes.extend([0, 0, *transform, 0, 0, 0, 0, 0, 0])
        bone = IDENTITY.copy()
        bone[12] = shift
        return [*lanes, *IDENTITY, 0.1, 3, 0, 0, 0, *bone]

    first = frame(20, -4)
    make_frames(game, first, frame(19, 0), frame(20, 4), startup=first, save_clock=True)
    result = subprocess.run(
        [pen, "run", "--game", game, "--gpu", "--size", "320x240", "--shots", game,
         "--script", "shot=a shot=b shot=c shot=d shot=e"],
        text=True, capture_output=True, check=True, env=dict(os.environ, PEN_FRAME_TIMES="1"),
    )
    counts = re.findall(r"shadow_reused (\d+) shadow_recorded (\d+)", result.stderr)
    assert counts == [("0", "20"), ("0", "19"), ("20", "0"), ("0", "20"), ("20", "0")], result.stderr
    for name, position in zip("abcde", (80, 160, 240, 240, 240)):
        pixels = shot_pixels(game / f"{name}.png")
        for x in (80, 160, 240):
            green = pixels[(120 * 320 + x) * 4 + 1]
            assert (green > 150 if x == position else green < 10), (name, x, green)
    print("[PASS] shadow replay across both joint buffers, changed draw count and moving transforms")
