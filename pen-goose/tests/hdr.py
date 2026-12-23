"""Render against synthetic display capabilities on an actual offscreen device."""
import os
from pathlib import Path
import shutil
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import native_c
from images import shot_pixels
from mesh import moving_shadow
from services import make_guest


def check_hdr(tmp, pen, example):
    root = tmp / "display"
    root.mkdir()
    out = Path(pen).resolve().parent
    src = out / "gpu-src"
    for f in [*src.glob("*.goose"), src / "decode.wgsl", Path(__file__).with_name("display_device.goose")]:
        shutil.copyfile(f, root / f.name)
    native_c.translate((src / "goosew").resolve(), root / "display_device.goose", root / "display.c", ["-O0"])
    subprocess.run(["cc", root / "display.c", "-ldl", "-lm", "-pthread", f"-Wl,-rpath,{out}",
                    f"-L{out}", "-lwgpu_native", "-lpen-gpu-callbacks", "-o", root / "pen-gpu"], check=True)
    shutil.copyfile(pen, root / "pen")
    (root / "pen").chmod(0o755)
    (root / "pen-bin").symlink_to(out / "pen-bin")
    game = root / "game"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    make_guest(game, [], clear=(0.5, 0.25, 0.75))
    image = root / "review.png"
    # The widths cover tight and padded GPU rows. The last row, including
    # its final pixel, must survive the HDR surface and PNG conversions.
    for display, mode, white, widths in [("sdr", 0, 203, [320]), ("extended", 1, 203, [1920, 1919]),
                                         ("linear", 2, 160, [1279]), ("pq", 3, 200, [1280])]:
        env = dict(os.environ, TEST_DISPLAY=display)
        info = subprocess.check_output([root / "pen-gpu", "--display"], env=env, text=True)
        space, nits, headroom = map(float, info.split())
        assert (space, nits) == (mode, white), info
        assert abs(headroom - [1.0, 1000 / 203, 4.0, 1000 / 203][mode]) < 0.00001
        for width in widths:
            command = [root / "pen", "run", "--headless", "--gpu", "--frames", "2",
                       "--size", f"{width}x32", "--screenshot", image]
            subprocess.run([*command, "--game", game], env=env, check=True, stdout=subprocess.DEVNULL)
            data = shot_pixels(image)
            assert len(data) == width * 32 * 4
            pixel = data[-4:]
            assert all(abs(a - b) <= 1 for a, b in zip(pixel, (128, 64, 191, 255))), (display, pixel)
            assert data == pixel * (width * 32)
        # Also render the textured sprites and replay the recorded frame.
        record = root / "live.penrec"
        subprocess.run([*command, "--game", example, "--record-input", record], env=env, check=True,
                       stdout=subprocess.DEVNULL)
        before = image.read_bytes()
        subprocess.run([*command, "--game", example, "--replay", record], env=env, check=True,
                       stdout=subprocess.DEVNULL)
        assert image.read_bytes() == before
    mesh = root / "hdr-mesh"
    moving_shadow(mesh)
    subprocess.run([root / "pen", "run", mesh, "--headless", "--gpu", "--size", "320x240",
                    "--script", "shot=a shot=b", "--shots", mesh],
                   env=dict(os.environ, TEST_DISPLAY="pq"), check=True, stdout=subprocess.DEVNULL)
    a, b = [shot_pixels(mesh / (name + ".png")) for name in "ab"]
    left, right = (4 * (120 * 320 + x) for x in (160, 232))
    assert a[left] < 30 and a[right] > 80 and b[left] > a[left] and b[right] < 30
    print("[PASS] display negotiation, extended sRGB, scRGB, HDR10 and padded PNG readback")
