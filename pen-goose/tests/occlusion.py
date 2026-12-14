"""A moving occluder, odd mip edges, a camera cut and meshlet retests."""

import subprocess

from instances import instance_fixture
from mesh import (
    IDENTITY,
    cluster_fixture,
    frame,
    make_frames,
    scene_packet,
    shot_pixels,
)


def picture(samples, count):
    header = frame(False)[:266]
    header[3], header[8], header[67], header[69], header[235] = count, 0, samples, 1, 0
    header[157:159] = [0, 0]
    return scene_packet(lambda *_: header, samples)


def occlusion_fixture(game, samples, cut=False):
    instance_fixture(game, 35)

    def packet(covered):
        lanes = picture(samples, 35)
        lanes[194] = int(cut and not covered)
        for i in range(35):
            t = IDENTITY.copy()
            scale = 1 if i == 0 else 0.06
            t[0] = t[5] = t[10] = scale
            t[12] = (0 if covered else 3) if i == 0 else ((i - 1) % 7 - 3) * 0.10
            t[13] = 0 if i == 0 else ((i - 1) // 7 - 2) * 0.10
            t[14] = (0.2 if i == 0 else 0.8) - 0.5 * scale
            lanes.extend([0, 0, *t, 4, int(i == 0), int(i > 0), 0, 1, 0])
        return lanes

    first, second = packet(True), packet(False)
    make_frames(game, first, second, second, startup=first)


def deferred_fixture(game, samples, mode, *, reverse=False, infinite=False, switch=False):
    cluster_fixture(game, samples)
    (game / "assets/mesh.wgsl").write_text("""
        @group(0) @binding(0) var<uniform> scene: array<vec4f,43>;
        @group(1) @binding(0) var<uniform> model: mat4x4f;
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
            return mat4x4f(scene[4],scene[5],scene[6],scene[7])*model*vec4f(p,1.0);
        }
        @fragment fn fragment() -> @location(0) vec4f {
            return vec4f(select(vec3f(0,1,0),vec3f(1,0,0),model[0].x>0.5),1);
        }
    """)

    def packet(covered, reversed_z):
        lanes = picture(samples, 1 + int(covered))
        # Near 0.1 and either far 10.1 or an infinite far plane.
        a, b = (-1.01, -0.101)
        if reversed_z:
            a, b = (0, 0.1) if infinite else (0.01, 0.101)
        lanes[36:52] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, a, -1, 0, 0, b, 0]
        # The object remains in the first draw slot across the reveal.
        for scale, z in [(0.2, -2), (1, -0.5)][: 1 + int(covered)]:
            model = IDENTITY.copy()
            model[0] = model[5] = model[10] = scale
            model[14] = z + 2 * scale
            lanes.extend([0, 0, *model, *([0] * 6)])
        return lanes + [5260632, 1, 65010, 2, mode, 0.25]

    first = packet(True, reverse and not switch)
    second = packet(switch, reverse)
    make_frames(game, first, second, first if switch else second, startup=first)


def capture_depth(game, pen):
    subprocess.run(
        [
            pen,
            "run",
            "--game",
            game,
            "--gpu",
            "--size",
            "321x241",
            "--script",
            "shot=a shot=b shot=c",
            "--shots",
            game,
        ],
        check=True,
    )
    a, b, c = [shot_pixels(game / (name + ".png")) for name in "abc"]
    return a, b, c


def check_occlusion(tmp, pen):
    for samples in (1, 4):
        for kind in ("instances", "cut", "flat", "dag"):
            game = tmp / f"occlusion-{samples}-{kind}"
            if kind in ("instances", "cut"):
                occlusion_fixture(game, samples, kind == "cut")
            else:
                deferred_fixture(game, samples, 1 if kind == "flat" else 2)
            a, b, c = capture_depth(game, pen)
            offset = 4 * (120 * 321 + 160)
            assert a[offset] > 200 and c[offset + 1] > 200
            if kind == "instances":
                # Prior-depth instance visibility catches up on the next frame.
                assert b[offset + 1] == 0
            else:
                # On cuts, and for deferred clusters, visibility is immediate.
                assert b == c
    print("[PASS] prior depth for batches, cuts and same-frame flat and DAG recovery at 1x and 4x")


def check_reversed_depth(tmp, pen):
    center = 4 * (120 * 321 + 160)
    for samples, mode in [(1, 0), (4, 0), (1, 1), (4, 2)]:
        for switch in (False, True):
            game = tmp / f"reverse-{samples}-{mode}-{switch}"
            deferred_fixture(game, samples, mode, reverse=True, infinite=samples == 4, switch=switch)
            a, b, c = capture_depth(game, pen)
            assert a[center] > 200
            if switch:
                # The near object stays in place. Switching the projection
                # must not expose the farther object or blank the frame.
                assert a == b == c
            else:
                assert b[center + 1] > 200 and b == c
    print("[PASS] finite and infinite reversed depth, mixed camera sequences and uncovered meshlets")
