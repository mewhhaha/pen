"""WebGL presentation, live keyboard input and Web Audio in exported games."""
import math
from pathlib import Path
import struct
import subprocess
import tempfile
import wave

from services import make_guest
from test_pen_goose import ensure_rust_guest_bundle, PEN_GOOSE


def compare(tmp, game, mode, script):
    site = tmp / mode
    expected = tmp / f"{mode}.png"
    subprocess.run([PEN_GOOSE, "build", "--web", "--game", game, "--out", site], check=True)
    subprocess.run([PEN_GOOSE, "run", game, "--data", tmp / "data", "--script", script,
                    "--shot", expected], check=True)
    subprocess.run(["node", Path(__file__).with_name("browser.mjs"), site, expected, mode], check=True)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/var/tmp") as tmp:
        tmp = Path(tmp)
        example, _ = ensure_rust_guest_bundle(tmp)
        compare(tmp, example, "keyboard", "wait=1 down=ArrowRight wait=3")
        game = tmp / "sound"
        assets = game / "assets"
        assets.mkdir(parents=True)
        (assets / "catalog.json").write_text('{"meshes":[],"materials":[],"sounds":["bell.wav"]}')
        with wave.open(str(assets / "bell.wav"), "wb") as stream:
            stream.setparams((1, 2, 22050, 0, "NONE", "PCM"))
            samples = [int(5000 * math.sin(i * 2 * math.pi * 440 / 22050)) for i in range(2205)]
            stream.writeframes(struct.pack("<2205h", *samples))
        make_guest(game, [], preferences=(0.5,), sounds=[(0, 0, 0.5, 0, 1, 24000, 0)])
        compare(tmp, game, "audio", "wait=1")
