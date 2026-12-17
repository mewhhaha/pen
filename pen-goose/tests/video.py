"""Known BT.709 frames sampled through a real material and guest packet."""
import json

from images import IMAGE, shot_pixels
from mesh import make_frames
from services import frame_header


def video_game(tmp):
    game = tmp / "movie"
    assets = game / "assets"
    assets.mkdir(parents=True)
    (assets / "catalog.json").write_text(json.dumps({
        "meshes": [], "materials": ["a.material.json", "b.material.json"], "sounds": [],
    }))
    for name in ("a", "b"):
        (assets / f"{name}.material.json").write_text(json.dumps({
            "shader": "movie.wgsl", "texture": "movie.y4m", "lighting": "unlit", "color": [1]*4,
        }))
    (assets / "movie.wgsl").write_text(IMAGE)
    data = b"YUV4MPEG2 W4 H2 F2:1 Ip C420mpeg2 XCOLORRANGE=LIMITED\n"
    for y, cb, cr in ((63, 102, 240), (173, 42, 26), (32, 240, 118)):
        data += b"FRAME tag\r\n" + bytes([y])*8 + bytes([cb])*2 + bytes([cr])*2
    (assets / "movie.y4m").write_bytes(data)

    def picture(time, playing, loop, speed):
        header = frame_header()
        header[8] = 1
        header[265] = 2
        sprite = [0, 0, 1000, 800, 0, 0, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0]
        # Last directive wins, even when it names another material.
        return header + sprite + [0, 1, 1, 0, 1, 1, time, playing, loop, speed]

    make_frames(game, picture(0, 1, 0, 1), picture(1, 0, 1, 2), picture(5, 0, 0, 0))
    return game


def check_video(tmp, draw):
    game = video_game(tmp)
    draw(game, "--shots", str(game), "--script", "shot=red shot=green shot=blue")
    for i, name in enumerate(("red", "green", "blue")):
        pixel = shot_pixels(game / f"{name}.png")[:4]
        assert all(abs(v - (255 if j in (i, 3) else 0)) <= 2 for j, v in enumerate(pixel)), (name, pixel)
    path = game / "assets/movie.y4m"
    path.write_bytes(path.read_bytes()[:-1])
    result = draw(game, "--frames", "3", "--shot", str(game / "bad.png"))
    assert result.stderr.count("video stream movie.y4m") == 1, result
    assert shot_pixels(game / "bad.png")[:4] == b"\xff"*4
    print("[PASS] video texture aliases, paused seek, loop, clamp and truncated stream")
