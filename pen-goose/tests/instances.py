"""Frame batching must preserve instance attributes and cull each view separately."""

import json
import os
import re
import subprocess
from pathlib import Path

from mesh import IDENTITY, make_frames, scale_fixture, scene_packet, shot_pixels


def instance_fixture(game, count=3):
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
    header = scene_packet(picture, 1)[:266]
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
    if count == 3:
        matches = re.findall(
            r"draws 1 instanced 1 instances 2 triangles 4 shadow_faces 0 culled 1 shadow_culled 2 ",
            result.stderr,
        )
        assert len(matches) >= 4, result.stderr
    else:
        uploads = re.findall(
            r"gpu_instances 35 cull_input 2536 cull_upload (\d+) instance_upload (\d+)", result.stderr
        )
        assert len(uploads) >= 4 and uploads[-1] == ("0", "0"), result.stderr
        assert any(int(values[1]) > 0 for values in uploads)
    for name, red, green in [("a", 80, 240), ("b", 240, 80), ("c", 80, 240), ("d", 80, 240)]:
        data = shot_pixels(game / (name + ".png"))
        for x, channel in [(red, 0), (green, 1)]:
            start = (120 * 320 + x) * 4
            assert data[start + channel] > 150 and data[start + 1 - channel] < 10, data[start : start + 4]
