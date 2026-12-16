"""Loading late geometry and images without changing the displayed frame."""
import json
import os
from pathlib import Path
import struct
import subprocess
import time
import zlib

from images import shot_pixels
from mesh import IDENTITY, filtering_fixture, make_frames
from services import frame_header


def check_late_assets(pen, tmp):
    game = tmp / "late-assets"
    filtering_fixture(game)
    assets = game / "assets"
    mesh = assets / "quad.mesh.json"
    # This includes joint/weight attributes and a rig. Keep the geometry
    # small on screen while the file crosses the native decoder threshold.
    mesh.write_text(mesh.read_text().ljust(40000))
    tex = assets / "colors.png"
    pixels = bytes([255, 0, 0, 255]) * 128**2
    tex.write_bytes(image_file(pixels))
    header = frame_header()
    header[3] = header[69] = 1
    header[20:52] = 2 * IDENTITY
    model = IDENTITY.copy()
    model[0] = 0.5
    picture = [*header, 0, 0, *model, 0, 0, 0, 0, 0, 0]
    make_frames(game, frame_header(), frame_header(), picture, third_after=48)
    cache = tmp / "late-cache"

    def play(enabled=True):
        shot = game / "final.png"
        result = subprocess.run(
            [pen, "run", game, "--gpu", "--headless", "--frames=54", "--size=160x128", "--shot", shot],
            env=dict(os.environ, XDG_CACHE_HOME=str(cache), PEN_FRAME_TIMES="1",
                     PEN_ASSET_PREFETCH=str(int(enabled))), check=True, text=True, capture_output=True,
            timeout=90,
        )
        return shot_pixels(shot), result.stderr

    reference, first = play()
    assert "asset prefetch" not in first
    hints, = (cache / "pen/assets/preload-v1").iterdir()
    assert hints.stat().st_size == 8
    warm, log = play()
    assert "asset prefetch hits 2 prepared 2" in log, log[-800:]
    assert warm == reference
    center = reference[4*(64*160+80):][:3]
    assert center[0] > 128 and center[1] < 32 and center != reference[:3], (center, reference[:3])
    hints.write_bytes(b"\xff" * 17)
    assert play()[0] == reference
    assert hints.stat().st_size == 8
    ordinary, log = play(False)
    assert ordinary == reference and "asset prefetch" not in log
    print("[PASS] late mesh and image, cold and prepared pixels, malformed hints and opt-out")


def words(*v):
    return struct.pack(f"<{len(v)}I", *v)


def image_file(rgba):
    data = zlib.compress(rgba, level=0)
    return b"GTEX" + bytes([2, 4, 0, 1]) + words(128, 128, len(data)) + data


def check_replaced_assets(pen):
    # Replace the inputs after the worker finishes, retaining their exact
    # lengths. Only a content match may take the prepared result.
    with subprocess.Popen([Path(pen).with_name("pen-gpu")], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as gpu:
        def send(data):
            gpu.stdin.write(data)
            gpu.stdin.flush()

        def value():
            return struct.unpack("<I", gpu.stdout.read(4))[0]

        def prepare(op, raw):
            send(words(6, op, len(raw)) + raw)
            end = time.monotonic() + 8
            while (reply := value()) == 0:
                assert time.monotonic() < end
                time.sleep(.002)
                send(words(6, op, 0))
            assert reply == 1

        def decode(raw):
            send(words(6, 0x3ffffff3, len(raw)) + raw)
            n = value()
            assert 0 < n <= 8 * 1024 * 1024
            return gpu.stdout.read(n)

        try:
            def triangle(x):
                return json.dumps(dict(positions=[0, 0, 0, x, 0, 0, 0, 1, 0], indices=[0, 1, 2],
                                       normals=[0, 0, 1]*3, uvs=[0, 0, 1, 0, 0, 1])).encode().ljust(40000)

            before, after = triangle(1), triangle(2)
            fresh = decode(after)
            prepare(0x3ffffff2, before)
            assert decode(before) != fresh == decode(after)

            old = image_file(bytes([2, 4, 8, 255]) * 128**2)
            pixels = bytes([80, 90, 100, 255]) * 128**2
            new = image_file(pixels)
            assert len(old) == len(new)
            prepare(0x3ffffff4, old)
            texture = words(2, 1, 128, 128, 1, 1, 1, 22, 3, 2)
            copy = words(39, 1, 25, 1, 128, 128)
            def preview(image, expected):
                send(words(6, 0x60000000 | len(texture)) + texture + words(0x3ffffffa, len(image)) + image +
                     words(len(copy)) + copy)
                assert gpu.stdout.read(28) == words(128, 128, 4, 0, 1, 1, 0)
                assert value() == len(expected) and gpu.stdout.read(len(expected)) == expected

            preview(new, pixels)
            # Opening jobs can complete out of order. Change an image without
            # changing its encoded length, then discard two unconsumed jobs.
            for red in (12, 34, 56):
                raw = image_file(bytes([red, 90, 100, 255]) * 128**2)
                assert len(raw) == len(new)
                send(words(6, 0x3fffffee, len(raw)) + raw)
            preview(new, pixels)
            preview(raw, bytes([56, 90, 100, 255]) * 128**2)
            send(words(6, 0x3fffffee, 0))
            preview(new, pixels)
            send(words(0))
            assert value() == 0 and gpu.wait(timeout=10) == 0
        finally:
            if gpu.poll() is None:
                gpu.kill()
    print("[PASS] same-size mesh and texture edits after background preparation")
