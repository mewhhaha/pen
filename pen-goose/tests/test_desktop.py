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


def check_device(tmp):
    # Run inside an isolated X server. No interaction with the user's desktop.
    from PIL import Image, ImageChops, ImageGrab
    game, _ = ensure_rust_guest_bundle(tmp)
    archive = tmp / "example.tar"
    subprocess.run([PEN_GOOSE, "build", "--desktop", "--game", game, "--out", archive], check=True)
    target = tmp / "package"
    target.mkdir()
    subprocess.run(["tar", "xf", archive, "-C", target], check=True)
    rec = target / "demo.penrec"
    final = target / "last.png"
    cmd = ["./play", "--size", "320x240", "--frames", "90", "--shot", final.name,
           "--record-input", rec.name]
    with subprocess.Popen(cmd, cwd=target, stderr=subprocess.PIPE, text=True) as proc:
        try:
            window = subprocess.check_output(["xdotool", "search", "--sync", "--name", "^Pen$"],
                                             timeout=10, text=True).splitlines()[0]
            subprocess.run(["xdotool", "windowfocus", window, "keydown", "Right",
                            "mousemove", "--window", window, "40", "60"], check=True)
            time.sleep(0.25)
            subprocess.run(["xdotool", "keyup", "Right"], check=True)
            live = ImageGrab.grab(xdisplay=os.environ["DISPLAY"]).convert("RGB")
            _, log = proc.communicate(timeout=30)
            assert proc.returncode == 0 and "rejected=0" in log, log
            assert len(live.getcolors(1 << 20)) > 2
        finally:
            if proc.poll() is None:
                proc.kill()
    events = [ev for frame in recorded_events(rec) for ev in frame]
    assert any(ev[:2] == (1, 1114369) for ev in events), events[:20]
    assert any(ev[:2] == (2, 1114369) for ev in events)
    assert any(ev[0] == 5 and ev[2:4] == (40, 60) for ev in events)
    replay = subprocess.run([PEN_GOOSE, "run", game, "--size", "320x240", "--replay", rec,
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
    print("[PASS] packaged SDL2 player, X11 pixels, keyboard, mouse and 90-frame replay")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/var/tmp") as tmp:
        if sys.argv[1:] == ["--virtual-display"]:
            check_device(Path(tmp))
        else:
            check_mixer(Path(tmp))
            subprocess.run(["xvfb-run", "-a", sys.executable, __file__, "--virtual-display"],
                           env={**os.environ, "SDL_VIDEODRIVER": "x11", "SDL_AUDIODRIVER": "dummy",
                                "SDL_RENDER_DRIVER": "software"}, check=True, timeout=60)
