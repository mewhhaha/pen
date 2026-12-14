"""Edits affect a paused picture without advancing the guest."""

import json
import os
import re
import select
import signal
import subprocess
from contextlib import contextmanager

from images import shot_pixels
from mesh import make_frames, scale_fixture, scene_packet


def panel_fixture(game):
    picture = scale_fixture(game)
    assets = game / "assets"
    (assets / "mesh.wgsl").write_text("""
        @group(1) @binding(0) var<uniform> draw: array<vec4f,11>;
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
          return vec4f(p.xy,0.5,1.0);
        }
        @fragment fn fragment() -> @location(0) vec4f { return vec4f(draw[8].rg,draw[10].z,1); }
    """)
    (assets / "mesh.material.json").write_text(
        '{ "shader":"mesh.wgsl","lighting":"unlit", "color": [1.0E+0, 0, 0, 1] }\n'
    )
    (assets / "alt.material.json").write_text('{"shader":"mesh.wgsl","lighting":"unlit","color":[0,1,0,1]}\n')
    frame = scene_packet(picture, 1)
    make_frames(game, frame, frame, frame, startup=frame, save_clock=True)


@contextmanager
def paused_game(pen, game, *mode):
    proc = subprocess.Popen(
        [
            pen,
            "run",
            str(game),
            "--headless",
            *mode,
            "--size",
            "320x240",
            "--history",
            "--devtools-listen",
            "127.0.0.1:0",
        ],
        start_new_session=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        assert select.select([proc.stderr], [], [], 30)[0]
        line = proc.stderr.readline()
        address = re.search(r"127\.0\.0\.1:\d+", line)
        assert address, line

        def request(*args, fail=False):
            r = subprocess.run(
                [pen, "remote", address.group(), *map(str, args)],
                text=True,
                check=False,
                capture_output=True,
                timeout=15,
            )
            assert bool(r.returncode) == fail, r
            return r.stdout.strip()

        assert request("pause") == "ok 0"
        yield request
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGTERM)
        proc.communicate(timeout=10)


def check_materials(pen, tmp, *mode):
    game = tmp / "material panel"
    panel_fixture(game)
    assets = game / "assets"
    catalog = assets / "catalog.json"
    data = json.loads(catalog.read_text())
    data["sounds"] = ["é.wav"]
    data["meshes"].append("missing.mesh.json")
    catalog.write_text(json.dumps(data))
    original = catalog.read_bytes()
    path = assets / "mesh.material.json"
    before = path.read_text()
    with paused_game(pen, game, *mode) as request:

        def position():
            return dict(row.split() for row in request("frame").splitlines())["position"]

        def shot(name):
            output = game / (name + ".png")
            assert request("shot", "--text", output) == "ok 0"
            assert position() == start
            pixels = shot_pixels(output)
            at = (120 * 320 + 160) * 4
            return tuple(pixels[at : at + 3])

        start = position()
        assert request("assets", 2) == "ok 1: 0 0 5 233 46 119 97 118"
        meshes = request("assets", 0).split(": ")[1].split()
        assert meshes[:3] == ["2", "1", "14"] and meshes[17:20] == ["3", "1", "17"]
        for args in [
            ("material_set", 0, 8, 1),
            ("material_set", 1.5, 0, 1),
            ("swap", 1, 0, "--text", "../game.json"),
        ]:
            assert request(*args, fail=True) == "failed"
        assert path.read_text() == before
        if "--gpu" in mode:
            original_color = shot("original")
            assert original_color[0] > 220 and original_color[1:] == (0, 0)
        assert request("material_set", 0, 0, 1.5) == "ok 0"
        assert request("material", 0).startswith("ok 0: 1.5 0 0 1 0 0 0 0 1 0 ")
        assert request("assets", 1).startswith("ok 2: 2 2 18 ")
        if "--gpu" in mode:
            assert shot("invalid") == original_color
        assert request("material_set", 0, 0, 0.125) == "ok 0"
        assert path.read_text() == before.replace("1.0E+0", "0.125")
        assert request("material_set", 0, 6, 0.5) == "ok 0"
        assert json.loads(path.read_text())["instanceParameters"] == [0, 0, 0.5, 0]
        if "--gpu" in mode:
            updated = shot("edited")
            assert 25 <= updated[0] <= 40 and updated[1] == 0 and 120 <= updated[2] <= 135
        assert request("swap", 1, 0, "--text", "alt.material.json") == "ok 0"
        assert request("material", 0).startswith("ok 0: 0 1 0 1 0 0 0 0 1 0 ")
        if "--gpu" in mode:
            assert shot("swapped")[1] > 220
        assert request("swap", 1, 0) == "ok 0"
        assert request("material", 0).startswith("ok 0: 0.125 0 0 1 0 0 0.5 0 1 1 ")
        assert request("assets", 1).startswith("ok 2: 2 4 18 ")
        if "--gpu" in mode:
            assert shot("restored") == updated
        assert position() == start and catalog.read_bytes() == original
    print("[PASS] catalog states, atomic material edits, last good revision and reversible swaps", *mode)
