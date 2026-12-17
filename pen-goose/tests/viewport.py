"""Inspect a live checkout while preserving the game picture and input."""

import json
import os
import shutil
import subprocess
import time
from pathlib import Path

from images import shot_pixels
from mesh import make_frames, outline_packets
from services import frame_header, recorded_events


def checkout(pen, tmp):
    project = tmp / "viewport"
    subprocess.run([pen, "new", project, "--plugin", "sample", "--entry", "src/input.bin"], check=True)
    subprocess.run(
        ["wat2wasm", Path(__file__).with_name("compiler.wat"), "-o", project / "sample.wasm"], check=True
    )
    config = project / "pen.json"
    manifest = json.loads(config.read_text())
    manifest["plugins"] = {"sample": {"wasm": "sample.wasm"}}
    manifest["compiler"]["devtools"] = "src/tools.bin"
    config.write_text(json.dumps(manifest))
    src = project / "src"
    make_frames(src, frame_header(), frame_header())
    (src / "game.wasm").rename(src / "tools.bin")
    game = tmp / "outlined"
    scene, _, _ = outline_packets(game)
    shutil.copytree(game / "assets", src / "assets", dirs_exist_ok=True)

    def node(idx, left, focus, hidden):
        return [idx, 0, 1, left, 0.6, 0.18, 0.21, 1, focus, 0, hidden] + [0] * 13

    nodes = node(1, 0.125, 1, 0) + node(2, 0.72, 0, 0) + node(3, 0.5, 0, 1)
    scene[159:161] = 3, len(nodes)
    scene[168] = 1
    # A point light and two visible controls in front of three draws.
    ext = scene.index(5260632)
    scene[ext:ext] = nodes + [0.35, -0.4, 0.5, 0.32, 1, 1, 1, 0, 0, 0, 0, 0, 0, 19]
    make_frames(src, scene, scene, startup=scene)
    (src / "game.wasm").rename(src / "input.bin")
    return project


def pixel(image, x, y):
    i = (320 * y + x) * 4
    return tuple(image[i : i + 3])


def check_viewport(pen, tmp):
    project = checkout(pen, tmp)
    script = (
        "wait=2 move=672,360 overlay=/viewport,on overlay-shot=full shot=clean "
        "overlay=/viewport,gizmos overlay-shot=hud overlay=/viewport,outlines overlay-shot=plain "
        "overlay=/viewport,ui overlay=/viewport,hud overlay-shot=none overlay=/viewport,toggle"
    )
    cmd = [
        pen,
        "run",
        "--project",
        project,
        "--gpu",
        "--headless",
        "--size",
        "320x240",
        "--fps",
        "60",
        "--frames",
        "16",
    ]
    subprocess.run(
        [
            *cmd,
            "--script",
            script,
            "--shots",
            project,
            "--record-input",
            project / "on.rec",
            "--overlay-shot",
            project / "off.png",
        ],
        check=True,
        timeout=45,
    )
    subprocess.run(
        [
            *cmd,
            "--script",
            "wait=2 move=672,360 wait=13",
            "--record-input",
            project / "base.rec",
            "--shot",
            project / "base.png",
        ],
        check=True,
        timeout=45,
    )
    assert (project / "on.rec").read_bytes() == (project / "base.rec").read_bytes()
    full, hud, plain, clean, none, off, base = [
        shot_pixels(project / (name + ".png"))
        for name in ("full", "hud", "plain", "clean", "none", "off", "base")
    ]
    assert clean == none == off == base
    assert pixel(full, 204, 120)[0] > 170 and pixel(hud, 204, 120)[0] == 0
    assert pixel(hud, 183, 112)[1] > 200 and pixel(plain, 183, 112)[1] == 0
    assert pixel(plain, 183, 112)[2] > 220  # Game-owned outline remains blue.
    assert pixel(plain, 40, 145)[0] > 220 and pixel(clean, 40, 145)[0] == 0
    assert pixel(plain, 122, 44)[2] > 70 and pixel(clean, 122, 44)[2] == 0
    print("[PASS] viewport commands, game and inspector outlines, UI, clean shots and input")


def check_selection(pen, tmp):
    """Run only on the private Xvfb display created by test_desktop."""
    project = checkout(pen, tmp)
    exercise_selection(pen, tmp, project, "dev")
    # Compile once without a watcher. Verify the CLI takes over the
    # compiler pipes for the device and runs a freshly compiled module.
    module = project / ".pen/runtime/game.wasm"
    module.write_bytes(b"stale")
    exercise_selection(pen, tmp, project, "run", "--window", "--aot", "--overlap")
    assert module.read_bytes() == (project / "src/input.bin").read_bytes()


def exercise_selection(pen, tmp, project, *mode):
    from PIL import ImageGrab

    tmp = tmp / mode[0]
    tmp.mkdir()
    rec = tmp / "viewport.rec"
    cmd = [
        pen,
        *mode,
        "--gpu",
        "--project",
        project,
        "--size",
        "320x240",
        "--fps",
        "60",
        "--frames",
        "120",
        "--record-input",
        rec,
        "--shot",
        tmp / "clean.png",
        "--overlay-shot",
        tmp / "selected.png",
    ]
    with subprocess.Popen(cmd, stderr=subprocess.PIPE, text=True) as proc:
        try:
            end = time.monotonic() + 15
            while True:
                assert proc.poll() is None, proc.stderr.read()
                colors = ImageGrab.grab(xdisplay=os.environ["DISPLAY"]).convert("RGB").getcolors(1 << 20)
                if colors is None or len(colors) > 3:
                    break
                assert time.monotonic() < end, "no game picture"
                time.sleep(0.025)
            win = subprocess.check_output(
                ["xdotool", "search", "--onlyvisible", "--name", "^Pen$"], text=True
            ).splitlines()[0]
            subprocess.run(
                [
                    "xdotool",
                    "windowfocus",
                    win,
                    "mousemove",
                    "--window",
                    win,
                    "224",
                    "120",
                    "key",
                    "F8",
                    "click",
                    "1",
                    "mousemove",
                    "--window",
                    win,
                    "96",
                    "120",
                ],
                check=True,
            )
            _, log = proc.communicate(timeout=25)
            assert proc.returncode == 0 and "Viewport overlay on" in log, log
        finally:
            if proc.poll() is None:
                proc.terminate()
    events = [ev for frame in recorded_events(rec) for ev in frame]
    assert not any(ev[0] in (1, 2) and ev[1] == 1114632 for ev in events)
    assert (3, 0, 224, 120, 0) in events and (4, 0, 224, 120, 0) in events
    pick = shot_pixels(tmp / "selected.png")
    assert min(pixel(pick, 122, 44)[:2]) > 220
    assert min(pixel(pick, 183, 112)[:2]) > 220
    assert pixel(shot_pixels(tmp / "clean.png"), 183, 112)[0] == 0
    print("[PASS] F8 selection, hover, game click and clean capture", *mode)
