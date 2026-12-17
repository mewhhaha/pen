"""Camera feeds, secondary viewports and the final full-size overlay."""
import json

from images import IMAGE, VERTEX, png, shot_pixels
from mesh import IDENTITY, make_frames, scale_fixture, scene_packet
from test_pen_goose import run


def translated(x):
    matrix = IDENTITY.copy()
    matrix[12] = x
    return matrix


def view(x, rect=(0, 0, 1, 1), *, target=None, size=(0, 0)):
    return [target or 0, *size, *rect, int(target is None), *translated(-x), *IDENTITY]


def camera_game(game):
    picture = scale_fixture(game)
    assets = game / "assets"
    (assets / "mesh.wgsl").write_text("""
        struct Matrices { view: mat4x4f, projection: mat4x4f };
        @group(0) @binding(0) var<uniform> camera: Matrices;
        @group(1) @binding(0) var<uniform> model: mat4x4f;
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
          return camera.projection * camera.view * model * vec4f(p, 1.0);
        }
        @fragment fn fragment() -> @location(0) vec4f {
          return select(vec4f(0,1,0,1), vec4f(1,0,0,1), model[3].x < 0);
        }
    """)
    (assets / "filter.wgsl").write_text(IMAGE)
    material = {"shader": "filter.wgsl", "color": [1, 1, 1, 1], "lighting": "unlit"}
    (assets / "filter.material.json").write_text(json.dumps(material))
    display = {**material, "texture": "monitor.png"}
    (assets / "monitor.material.json").write_text(json.dumps(display))
    (assets / "monitor.png").write_bytes(png(1, 1, 8, 6, bytes([0, 255, 0, 255, 255])))
    catalog = json.loads((assets / "catalog.json").read_text())
    catalog["materials"].extend(["monitor.material.json", "display.material.json", "cycle.material.json"])
    (assets / "catalog.json").write_text(json.dumps(catalog))
    (assets / "display.material.json").write_text(json.dumps({**display, "shader": "display.wgsl"}))
    (assets / "display.wgsl").write_text("""
        struct Matrices { view: mat4x4f, projection: mat4x4f };
        @group(0) @binding(0) var<uniform> camera: Matrices;
        @group(1) @binding(0) var<uniform> model: mat4x4f;
        @group(1) @binding(1) var monitor: texture_2d<f32>;
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f {
          return camera.projection * camera.view * model * vec4f(p, 1.0);
        }
        @fragment fn fragment(@builtin(position) xy: vec4f) -> @location(0) vec4f {
          let dims = textureDimensions(monitor);
          if xy.x > 210.0 { return vec4f(vec2f(dims)/256.0,0,1); }
          return textureLoad(monitor, vec2i(dims/2u), 0);
        }
    """)
    (assets / "cycle.material.json").write_text(json.dumps({
        **material, "shader": "cycle.wgsl", "scene_filter": True
    }))
    (assets / "cycle.wgsl").write_text(VERTEX + """
        @group(0) @binding(4) var current: texture_2d<f32>;
        @fragment fn fragment(c: Corner) -> @location(0) vec4f {
          return textureLoad(current, vec2i(c.position.xy),0).gbra;
        }
    """)

    def make(cameras, *, monitor=False, filters=0, inset=False, samples=1):
        frame = scene_packet(picture, 1)[:266]
        frame[3], frame[8] = 2 + int(monitor), 1 + int(monitor) + filters
        frame[67], frame[264] = samples, len(cameras)
        for x in (-5, 5):
            frame.extend([0, 0, *translated(x), *([0]*6)])
        if monitor:
            frame.extend([0, 3, *IDENTITY, *([0]*6)])
            frame.extend([10, 10, 100, 70, 0, 0, 1, 1, 1, 1, 1, 1, 2, 0, 0, 0, 0])
        frame.extend([140, 90, 40, 60, 0, 0, 1, 1, 0, 0, 1, 1, 1, 0, 0, 0, 0])
        frame.extend([0, 0, 320, 240, 0, 0, 1, 1, 1, 1, 1, 1, 4, 0, 0, 0, 0] * filters)
        if inset:
            frame[9:11] = [1, 1]
            frame.extend([120, 32, 96, 96, *IDENTITY, *IDENTITY, .25, .75, .5, *([0]*6), 1, 0, 0])
            frame.extend([0, 0, *IDENTITY, *([0]*6)])
        for camera in cameras:
            frame.extend(camera)
        return frame

    return make


def camera_frames(game):
    make = camera_game(game)
    first = make([view(-5, target=3)], monitor=True)
    second = make([view(5, target=3, size=(63, 25))], monitor=True)
    third = make([view(-5, target=3, size=(63, 25)),
                  view(0, (0, 0, .66, 1)), view(5, (.66, 0, .34, 1))], monitor=True)
    make_frames(game, first, second, third, save_clock=True)
    return make


def check_cameras(tmp, pen):
    game = tmp / "camera-targets"
    make = camera_frames(game)
    options = [pen, "run", game, "--headless", "--gpu", "--size", "320x240", "--fps", "60"]

    def capture(*frames):
        if frames:
            make_frames(game, *frames, save_clock=True)
        run([*options, "--script", "shot=a shot=b shot=c", "--shots", game])
        return [shot_pixels(game / f"{stem}.png") for stem in "abc"]

    def pixel(frame, x, y, expected):
        i = (320*y + x)*4
        actual = tuple(frame[i:i+3])
        assert all(abs(a-b) <= 1 for a, b in zip(actual, expected)), (x, y, actual, expected)

    # A single authored image has two independent users. Only the 3D panel
    # sees the active feed. Its right side reports the source dimensions.
    a, b, c = capture()
    for frame, color in zip((a, b, c), [(226, 0, 0), (0, 226, 0), (226, 0, 0)]):
        pixel(frame, 47, 27, (255, 0, 255))
        pixel(frame, 35, 157, color)
        pixel(frame, 160, 120, (0, 0, 255))
    pixel(a, 260, 108, (242, 242, 0))
    pixel(b, 260, 108, (63, 25, 0))
    pixel(c, 260, 108, (0, 242, 0))

    # When a camera turns toward itself it sees its last completed image,
    # including across a resize. Each further round applies the display curve.
    a, b, c = capture(*[make([view(x, target=3, size=(w, w))], monitor=True)
                        for x, w in [(-5, 100), (0, 200), (0, 200)]])
    for frame, red in zip((a, b, c), (226, 194, 137)):
        pixel(frame, 35, 157, (red, 0, 0))
    recording = game / "cameras.penrec"
    run([*options, "--overlap", "--frames", "3", "--record-input", recording, "--shot", game / "last.png"])
    run([*options, "--replay", recording, "--shot", game / "replay.png"])
    assert c == shot_pixels(game / "last.png") == shot_pixels(game / "replay.png")
    print("[PASS] camera texture resize, shared sprite image, feedback, overlap and replay")

    pair = [view(-5, (0, 0, .5, 1)), view(5, (.5, 0, .5, 1))]
    a, b, c = capture(make(pair, filters=2), make(pair, filters=1), make(pair, inset=True))
    for frame, left, right in [(a, (0, 242, 0), (0, 0, 242)), (b, (0, 0, 242), (242, 0, 0))]:
        pixel(frame, 35, 157, left)
        pixel(frame, 260, 108, right)
        pixel(frame, 160, 120, (0, 0, 255))
    pixel(c, 122, 108, (0, 242, 0))
    pixel(c, 110, 108, (242, 0, 0))

    a, b, c = capture(make([view(5, (0, 0, .75, .5)), view(-5, (.25, .25, .75, .75))]),
                      make([], samples=4), make([view(5, (.2, .2, .6, .6))], samples=4))
    pixel(a, 47, 27, (0, 242, 0))
    pixel(a, 121, 108, (242, 0, 0))
    pixel(a, 35, 157, (0, 0, 0))
    pixel(b, 121, 108, (0, 0, 0))
    pixel(c, 121, 108, (0, 242, 0))
    pixel(c, 47, 27, (0, 0, 0))

    reflected = view(0, target=3)
    reflected[8] = -1
    for target, reason in [(view(5, (.6, 0, .5, 1)), "viewport must lie within"),
                           (view(5, (0, 0, .0001, 1)), "empty pixel rectangle"),
                           (reflected, "requires a right-handed view")]:
        make_frames(game, make([target]), make([]))
        failure = run([*options, "--frames", "1", "--shot", game / "invalid.png"], check=False)
        assert failure.returncode and reason in failure.stderr, (reason, failure)
    print("[PASS] split camera stacking, filters, insets, MSAA transitions and invalid cameras")
