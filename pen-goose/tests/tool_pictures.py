"""Verify the console sees clean timeline pictures and isolated previews."""

import json
import subprocess
import time
from pathlib import Path

from services import frame_header
from images import IMAGE, png, shot_pixels
from material_panel import panel_fixture
from mesh import make_frames
from remote_tools import paused_game


def atlas_game(game):
    panel_fixture(game)
    assets = game / "assets"
    path = assets / "catalog.json"
    catalog = json.loads(path.read_text())
    catalog["materials"].append("atlas.material.json")
    path.write_text(json.dumps(catalog))
    (assets / "atlas.material.json").write_text(
        '{"shader":"sprite.wgsl","texture":"atlas.png","color":[1,1,1,1],"lighting":"unlit"}'
    )
    (assets / "sprite.wgsl").write_text(IMAGE)
    (assets / "atlas.png").write_bytes(png(1024, 640, 8, 6, bytes((4 * 1024 + 1) * 640)))


def check_tool_pictures(pen, scratch, *mode):
    game = Path(scratch) / "console-atlas"
    atlas_game(game)
    # Timeline slot zero is centered in the first sprite. The second sprite
    # shows the mesh preview. Each request is repeated until a picture exists.
    tools = game / ".pen/runtime"
    tools.mkdir(parents=True)
    header = frame_header()
    header[8] = 2
    header[161:163] = [2, 16]
    sprites = []
    for row in (0, 2):
        sprites.extend(
            [0, (row // 2) * 80, 128, 80, 0, row / 8, 0.125, (row + 1) / 8, 1, 1, 1, 1, 2, 0, 0, 0, 0]
        )
    requests = [9, 5, 19, 1, 2, 0, 0, 0, 10, 5, 29, 0, 0, 0, 16, 0]
    frame = header + sprites + requests
    make_frames(tools, frame, frame, frame)
    (tools / "game.wasm").rename(tools / "devtools.wasm")
    cmd = [pen, "run", "--game", str(game), "--size", "320x240", "--frames", "33", *mode]
    subprocess.run(
        [*cmd, "--shot", game / "plain.png", "--record-input", game / "plain.penrec"],
        check=True,
        capture_output=True,
    )
    result = subprocess.run(
        [
            *cmd,
            "--overlay",
            "--shots",
            game,
            "--script",
            "overlay-shot=before wait=32",
            "--overlay-shot",
            game / "tools.png",
            "--shot",
            game / "clean.png",
            "--record-input",
            game / "tracked.penrec",
        ],
        capture_output=True,
        timeout=60,
        check=False,
        text=True,
    )
    assert result.returncode == 0, (result.stderr, result.stdout)
    assert (game / "plain.penrec").read_bytes() == (game / "tracked.penrec").read_bytes()
    assert shot_pixels(game / "plain.png") == shot_pixels(game / "clean.png")
    pixels = shot_pixels(game / "tools.png")
    assert shot_pixels(game / "before.png") != pixels

    def rgb(x, y):
        at = (y * 320 + x) * 4
        return tuple(pixels[at : at + 3])

    assert rgb(0, 40) == (0, 0, 0), rgb(0, 40)
    for y in (40, 120):
        pixel = rgb(64, y)
        assert pixel[0] > 120 and max(pixel[1:]) < 8, (y, pixel)
    print("[PASS] thumbnail letterbox, preview draw and unchanged clean frame and recording", *mode)


def check_slots(pen, scratch):
    game = Path(scratch) / "console-timeline"
    atlas_game(game)
    with paused_game(pen, game) as request:
        assert request("preview", 0, 0, 0, 16, fail=True) == "failed"
        assert request("pictures", 1, 2) == "ok 0"
        for args in [(0, 0, 0, 15), (2, 0, 0, 16), (1, 0, 0, 64)]:
            assert request("preview", *args, fail=True) == "failed"
        for kind in (0, 1):
            assert request("preview", kind, 0, 0, 16) == "ok 0"
            assert request("preview", kind, 0, 0, 16) == "ok 1"

        def position():
            return int(dict(row.split() for row in request("frame").splitlines())["position"])

        def advance(target):
            assert request("step", target - position()) == "ok 0"
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline:
                time.sleep(0.2)
                if position() == target:
                    return
            raise AssertionError((position(), target))

        target = (position() // 30 + 17) * 30
        advance(target)
        expected = "ok 16:" + "".join(f" {i % 16} {target - 30 * (16 - i)}" for i in range(1, 17))
        assert request("pictures", 0, -1) == expected
        advance(target + 30)
        assert request("pictures", 0, -1) == expected
    print("[PASS] preview status, 16-slot timeline rollover and capture stop")
