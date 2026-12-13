"""Verify the AOT device stream, SDL window, live input and packaged replay."""
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import time
import wave

from services import make_guest, recorded_events
from dev import check_dev_shaders
from test_pen_goose import ensure_rust_guest_bundle, PEN_GOOSE, PEN_GOOSE_DIR

PLAYER = Path(PEN_GOOSE_DIR) / "out/player-bin"


def audio_blocks(game, frames=3, rejected=False):
    # Feed zero live events to the AOT player and inspect the actual device stream.
    cmd = [PLAYER, "--allow-files", str(game), "--", "--window", "--game", game,
           "--data", game / "data", "--size", "8x8", "--frames", str(frames)]
    run = subprocess.run(cmd, input=bytes(4 * frames), capture_output=True, timeout=30)
    assert run.returncode == 0, run.stderr
    data = run.stdout
    assert data[:8] == struct.pack("<II", 8, 8)
    pos = 8
    for _ in range(frames):
        assert data[pos:pos+4] == struct.pack("<I", 1)
        pos += 4
        if rejected:
            continue
        assert data[pos:pos+4] == struct.pack("<I", 2)
        pos += 4 + 8 * 8 * 4
        yield struct.unpack_from("<1600f", data, pos)
        pos += 6400
    assert data[pos:] == bytes(4), run.stderr


def check_mixer(tmp):
    game = tmp / "audio"
    assets = game / "assets"
    assets.mkdir(parents=True)
    (assets / "catalog.json").write_text(json.dumps({
        "meshes": [], "materials": [], "sounds": ["step.wav", "noise.sound"],
    }))
    with wave.open(str(assets / "step.wav"), "wb") as stream:
        stream.setparams((1, 2, 48000, 0, "NONE", "PCM"))
        stream.writeframes(struct.pack("<1600h", *([16384] * 800 + [-16384] * 800)))
    bus = (0.5, 24000, 0, 0, 1, 0, 0, 0, 0, 0)
    voice = (17, 0, 0, 1, -1, 1, 24000, 0, 1, 0, 0, 0)
    make_guest(game, [], buses=[bus], voices=[voice])
    blocks = list(audio_blocks(game))
    for block, level in zip(blocks, [0.25, -0.25, 0.25]):
        assert set(block[::2]) == {level} and set(block[1::2]) == {0.0}
    make_guest(game, [], voices=[(17, 3, *voice[2:])])
    assert not list(audio_blocks(game, rejected=True))
    recipe = dict(pen_sound=1, rate=8000, frames=8000, crossfade=400, seed=81, peak=0.7,
                  nodes=[dict(op="noise"), dict(op="constant", value=0.02),
                         dict(op="lowpass", input=0, coefficient=1)])
    (assets / "noise.sound").write_text(json.dumps(recipe))
    make_guest(game, [], voices=[(17, 1, *voice[2:])])
    raw = list(audio_blocks(game))
    assert raw == list(audio_blocks(game))
    assert 0.05 < max(map(abs, raw[0])) <= 0.70001
    print("[PASS] stereo device samples, voice continuity, looping, bus gain, rejection and seeded recipes")


def check_clipboard(tmp):
    # Only called from the private Xvfb session. Copy before any paste.
    game = tmp / "clipboard"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    chars = list(map(ord, "λ🙂語A"))
    zeros = [0] * 4
    make_guest(game, [(31, 1, 0, zeros, chars), (32, 1, 1, zeros, []),
                      (33, 1, 9, zeros, []), (34, 1, 0, zeros, [65, 0, 66])])
    rec = tmp / "clipboard.penrec"
    cmd = [PEN_GOOSE, "desktop", game, "--size", "64x64", "--frames", "2",
           "--data", tmp / "device-data", "--record-input", rec]
    for enabled in (False, True):
        run = subprocess.run(cmd + (["--clipboard"] if enabled else []), capture_output=True,
                             text=True, timeout=15)
        assert run.returncode == 0 and "rejected=0" in run.stderr, run.stderr
        replies = [e for e in list(recorded_events(rec))[1] if e[0] in (13, 14)]
        if enabled:
            assert replies == [(13, 0, 31, 4, 0), (13, 0, 32, 0, 4),
                               (14, 32, *chars[:3]), (14, 32, chars[3], 0, 0),
                               (13, 3, 33, 0, 0), (13, 2, 34, 0, 0)], replies
        else:
            assert replies == [(13, 1, 31, 0, 0), (13, 1, 32, 0, 0),
                               (13, 3, 33, 0, 0), (13, 1, 34, 0, 0)], replies
    subprocess.run([PEN_GOOSE, "run", game, "--size", "64x64", "--replay", rec],
                   timeout=15, check=True)
    print("[PASS] opt-in Unicode clipboard, recorded replies and headless replay")


def check_device(tmp, gpu=False):
    # Run inside an isolated X server. No interaction with the user's desktop.
    from PIL import Image, ImageChops, ImageGrab
    game, _ = ensure_rust_guest_bundle(tmp)
    archive = tmp / "example.tar"
    flags = ["--gpu"] if gpu else []
    # Replay the compiled guest's recording in the interpreter.
    aot = ["--aot"] if gpu and PLAYER.with_name("pen-guest").exists() else []
    subprocess.run([PEN_GOOSE, "build", "--desktop", *flags, *aot, "--game", game, "--out", archive], check=True)
    target = tmp / "package"
    target.mkdir()
    subprocess.run(["tar", "xf", archive, "-C", target], check=True)
    rec = target / "demo.penrec"
    final = target / "last.png"
    cmd = ["./play", *flags, "--size", "320x240", "--frames", "90", "--shot", final.name,
           "--record-input", rec.name]
    with subprocess.Popen(cmd, cwd=target, stderr=subprocess.PIPE, text=True) as proc:
        try:
            # SDL may replace the initial X window while creating a renderer.
            # Resolve the window id only after a frame has actually been painted.
            deadline = time.monotonic() + 15
            while True:
                assert proc.poll() is None, proc.stderr.read()
                live = ImageGrab.grab(xdisplay=os.environ["DISPLAY"]).convert("RGB")
                colors = live.getcolors(1 << 20)
                if colors is None or len(colors) > 2:
                    break
                assert time.monotonic() < deadline, "no frame presented"
                time.sleep(0.03)
            window = subprocess.check_output(
                ["xdotool", "search", "--onlyvisible", "--name", "^Pen$"], text=True
            ).splitlines()[0]
            subprocess.run(["xdotool", "windowfocus", window, "keydown", "Right",
                            "mousemove", "--window", window, "40", "60"], check=True)
            time.sleep(0.25)
            subprocess.run(["xdotool", "keyup", "Right"], check=True)
            _, log = proc.communicate(timeout=30)
            assert proc.returncode == 0 and "rejected=0" in log, log
        finally:
            if proc.poll() is None:
                proc.kill()
    events = [ev for frame in recorded_events(rec) for ev in frame]
    assert any(ev[:2] == (1, 1114369) for ev in events), events[:20]
    assert any(ev[:2] == (2, 1114369) for ev in events)
    assert any(ev[0] == 5 and ev[2:4] == (40, 60) for ev in events)
    replay = subprocess.run([PEN_GOOSE, "run", game, *flags, "--size", "320x240", "--replay", rec,
                             "--shot", tmp / "replay.png"], text=True, capture_output=True, check=True)
    assert replay.stdout.split("fnv1a=")[1].split()[0] in log
    assert final.read_bytes() == (tmp / "replay.png").read_bytes()
    # Send the verified reference frame through SDL and sample the X11 window.
    with subprocess.Popen([target / "pen-window"], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as dev:
        try:
            img = Image.open(final).convert("RGBA")
            dev.stdin.write(struct.pack("<III", 320, 240, 2) + img.tobytes() + bytes(6400) + struct.pack("<I", 1))
            dev.stdin.flush()
            count, = struct.unpack("<I", dev.stdout.read(4))
            dev.stdout.read(count * 20)
            actual = ImageGrab.grab(xdisplay=os.environ["DISPLAY"]).convert("RGB")
            x, y = (actual.width - 320) // 2, (actual.height - 240) // 2
            assert ImageChops.difference(img.convert("RGB"), actual.crop((x, y, x+320, y+240))).getbbox() is None
            dev.stdin.write(bytes(4))
            dev.stdin.flush()
            assert dev.wait(timeout=5) == 0
        finally:
            if dev.poll() is None:
                dev.kill()
    print("[PASS] packaged SDL2 player, X11 pixels, keyboard, mouse and 90-frame replay", *flags, *aot)
    if gpu:
        check_dev_shaders(PEN_GOOSE, tmp, game)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/var/tmp") as tmp:
        if sys.argv[1:] == ["--virtual-gpu"]:
            check_device(Path(tmp), gpu=True)
        elif sys.argv[1:] == ["--virtual-display"]:
            check_device(Path(tmp))
            check_clipboard(Path(tmp))
        else:
            gpu = sys.argv[1:] == ["--gpu"]
            if not gpu:
                check_mixer(Path(tmp))
            mode = "--virtual-gpu" if gpu else "--virtual-display"
            subprocess.run(["xvfb-run", "-a", sys.executable, __file__, mode],
                           env={**os.environ, "SDL_VIDEODRIVER": "x11", "SDL_AUDIODRIVER": "dummy",
                                "SDL_RENDER_DRIVER": "software"}, check=True, timeout=60)
