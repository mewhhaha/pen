"""Run a real plugin watcher, local development server and browser."""
import json
import os
from pathlib import Path
import re
import select
import shutil
import subprocess
import time
from urllib.error import HTTPError
from urllib.request import Request, urlopen

from services import frame_header
from audio import frame, tone
from dev import counter
from remote_tools import counter_guest
from images import VERTEX
from tool_pictures import atlas_game


def check_web_dev(pen, tmp, gpu=False):
    project = tmp / "web project"
    subprocess.run([pen, "new", project, "--plugin", "sample", "--entry", "src/input.bin"], check=True)
    subprocess.run(["wat2wasm", Path(__file__).with_name("compiler.wat"), "-o", project / "sample.wasm"],
                   check=True)
    config = project / "pen.json"
    manifest = json.loads(config.read_text())
    manifest["plugins"] = {"sample": {"wasm": "sample.wasm"}}
    manifest["compiler"]["devtools"] = "src/tools.bin"
    config.write_text(json.dumps(manifest))
    src = project / "src"
    picture = frame(synths=[tone(2, 1)])
    picture[8] = 1
    picture[266:266] = [0, 0, 960, 640, 0, 0, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0]
    program = counter(tmp, picture=picture)
    assets = src / "assets"
    atlas = tmp / "preview"
    atlas_game(atlas)
    shutil.copytree(atlas / "assets", assets, dirs_exist_ok=True)
    catalog = json.loads((assets / "catalog.json").read_text())
    catalog["materials"] = ["fill.material.json", "console.json", "atlas.material.json", "mesh.material.json"]
    (assets / "catalog.json").write_text(json.dumps(catalog))
    (assets / "fill.material.json").write_text(json.dumps({
        "shader": "fill.wgsl", "lighting": "unlit", "color": [1]*4}))
    (assets / "fill.wgsl").write_text(VERTEX +
        "@fragment fn fragment(c: Corner) -> @location(0) vec4f { return vec4f(1,0,0,1); }")

    (assets / "console.json").write_text(json.dumps({
        "shader": "console.wgsl", "lighting": "unlit", "color": [1]*4}))
    (assets / "console.wgsl").write_text(VERTEX +
        "@fragment fn fragment(c: Corner) -> @location(0) vec4f { return c.color; }")
    def overlay(rgb, operation):
        picture = frame_header()
        picture[8] = 1
        picture[161:163] = [1, 8]
        picture.extend([0, 0, 96, 96, 0, 0, 1, 1, *rgb, 1, 1, 0, 0, 0, 0])
        if operation == 1:
            label = list(map(ord, "Tools"))
            button = [51, 0, 3, 0, 0, 96, 96, 1, *([0]*12), 4, len(label), len(label), 0, *label]
            picture[159:161] = [1, len(button)]
            picture.extend(button)
        picture.extend([9, 5, operation, int(operation == 1), 0, 0, 0, 0])
        if operation == 1:
            picture[161:163] = [2, 16]
            picture.extend([17, 5, 34, 0, 0, 0, 0, 0])
        return counter(tmp, picture=picture)

    tools = overlay([0, 0, 1], 1)
    (src / "tools.bin").write_bytes(tools)
    (tmp / "bad-tools.wasm").write_bytes(counter(tmp, schema=2))
    (tmp / "pause.wasm").write_bytes(overlay([1, 1, 0], 4))
    (tmp / "play.wasm").write_bytes(overlay([0, 1, 1], 5))
    # Ask for the mesh preview in slot 16 and sample only that tile.
    picture = frame_header()
    picture[8] = 1
    picture[161:163] = [2, 16]
    picture.extend([0, 0, 96, 96, 0, .25, .125, .375, 1, 1, 1, 1, 2, 0, 0, 0, 0])
    picture.extend([9, 5, 19, 0, 2, 0, 0, 0, 10, 5, 29, 0, 0, 3, 16, 0])
    (tmp / "preview.wasm").write_bytes(counter(tmp, picture=picture))
    # Switch to an Ink guest with unsorted, repeated tunable overrides.
    counter_guest(tmp / "tuned")
    # Ask the host to record between two game ticks. The console keeps
    # running after the download so a duplicate toggle would be visible.
    record = frame_header()
    record[161:163] = [1, 8]
    op = 512 + 4*(2 + len(record) + 2)
    record.extend([30, 5, 0, 0, 0, 0, 0, 0])
    counter_guest(tmp / "record", frame=record,
                  declarations="(global $count (mut i32) (i32.const 0))",
                  on_frame=f"""(global.set $count (i32.add (global.get $count) (i32.const 1)))
                    (f32.store (i32.const {op}) (select (f32.const 10) (f32.const 0)
                      (i32.or (i32.eq (global.get $count) (i32.const 3))
                              (i32.eq (global.get $count) (i32.const 8)))))
                    (if (i32.eq (global.get $count) (i32.const 10))
                      (then (f32.store (i32.const {op}) (f32.const 37))))
                    (if (i32.eq (global.get $count) (i32.const 11))
                      (then (f32.store (i32.const {op}) (f32.const 11))))""")
    # Two Bake requests in one turn, then Log for all subsequent turns.
    requests = frame_header()
    requests[161:163] = [2, 16]
    op = 512 + 4*(2 + len(requests) + 2)  # length, response tag, header, request ID and service
    requests.extend([11, 5, 13, 0, 0, 0, 0, 0, 12, 5, 13, 0, 0, 0, 0, 0])
    counter_guest(tmp / "bake", frame=requests,
                  declarations="(global $count (mut i32) (i32.const 0))",
                  on_frame=f"""(global.set $count (i32.add (global.get $count) (i32.const 1)))
                    (if (i32.gt_u (global.get $count) (i32.const 2)) (then
                      (f32.store (i32.const {op}) (f32.const 0))
                      (f32.store (i32.const {op + 32}) (f32.const 0))))""")
    (src / "input.bin").write_bytes(program)
    (tmp / "passive.wasm").write_bytes(tools)
    (tmp / "fault.wasm").write_bytes(counter(tmp, version=4, sprite=True, reject_at=3))
    (tmp / "next.wasm").write_bytes(counter(tmp, version=2, sprite=True))
    (tmp / "refuse.wasm").write_bytes(counter(tmp, version=3, refuse=True, sprite=True))
    (src / "assets/a b.png").write_bytes(b"fixture")
    tunables = src / "tunables.json"
    original = ('{ "tunables": [\n'
                '  {"name":"camera.zoom_speed", "min":0, "max":2, "default": 0.001, "step":0.001},\n'
                '  {"name":"gravity", "min":-20, "max":0, "default": -10}\n'
                ']}\n')
    tunables.write_text(original)
    # The static site must run the same plugin-built console without
    # a watcher. A failed compact export must leave the site intact.
    site = tmp / "static-console"
    (src / "tools.bin").write_bytes((tmp / "record/game.wasm").read_bytes())
    build = [pen, "build", "--project", project, "--web", "--out", site]
    subprocess.run(build, check=True)
    rejected = subprocess.run([*build, "--web-compact"], capture_output=True)
    assert rejected.returncode and b"cannot include a dev tools program" in rejected.stderr, rejected
    subprocess.run(["node", Path(__file__).with_name("browser.mjs"), site, tmp, "console"], check=True)
    (src / "tools.bin").write_bytes(tools)
    log = b""
    options = ["--gpu"] if gpu else []
    host = tmp / ("development GPU host" if gpu else "development host")
    shutil.copytree(Path(pen).parent / "browser", host)
    with (host / "index.html").open("a") as page:
        page.write("<!-- development override -->")
    server = subprocess.Popen(
        [pen, "web", "--project", src, "--port", "0", *options], stderr=subprocess.PIPE,
        env={**os.environ, "PEN_WEB_HOST": str(host)},
    )
    try:
        deadline = time.monotonic() + 60
        while not (address := re.search(rb"http://127\.0\.0\.1:\d+/", log)):
            assert select.select([server.stderr], [], [], max(0, deadline-time.monotonic()))[0], log
            chunk = server.stderr.read1(4096)
            assert chunk, log
            log += chunk
        url = address[0].decode()

        def read(path):
            with urlopen(url + path, timeout=15) as result:
                return result.read()

        assert int(read("__pen/revision")) == 2
        assert read("devtools.wasm") == tools
        assert read("game.wasm") == program
        assert read("catalog.json") == (src / "assets/catalog.json").read_bytes()
        assert read("assets/a%20b.png") == b"fixture"
        assert json.loads(read("assets/saved.json")) == {"format": "opaque"}
        assert b"game/src/assets/a b.png" in read("files.json")
        with urlopen(url, timeout=15) as page:
            assert page.headers["Cross-Origin-Opener-Policy"] == "same-origin"
            assert page.headers["Cross-Origin-Embedder-Policy"] == "require-corp"
            assert b"development override" in page.read()
        with urlopen(url + "device_worker.js", timeout=15) as worker:
            assert worker.headers["Cross-Origin-Embedder-Policy"] == "require-corp"
            assert worker.headers.get_content_type() == "text/javascript"
        def bake(values, status):
            request = Request(url+"__pen/bake", json.dumps(values).encode(),
                              {"Content-Type": "application/json", "Origin": url[:-1]})
            try:
                with urlopen(request, timeout=5) as response:
                    assert response.status == status
                    return response.read()
            except HTTPError as error:
                assert error.code == status, error.read()
                error.close()

        def tune_id(name):
            h = 0x811c9dc5
            for b in name.encode():
                h = ((h ^ b) * 16777619) & 0xffffffff
            return ((h >> 24) ^ h) & 0xffffff

        zoom, gravity = tune_id("camera.zoom_speed"), tune_id("gravity")
        bake([[zoom, 1], [gravity, 7]], 400)
        bake([[zoom, 1], [zoom, 0]], 400)
        bake([[123, 1]], 400)
        assert tunables.read_text() == original
        values = [[gravity, -9.81], [zoom, 0.002]]
        assert b"0.001 -> 0.002" in bake(values, 200)
        assert tunables.read_text() == original.replace(" 0.001,", " 0.002,").replace("-10", "-9.81")
        assert b"nothing to bake" in bake(values, 200)
        subprocess.run(["node", Path(__file__).with_name("development.mjs"), url, src, tmp, *options],
                       check=True, timeout=120)
        # Replay against the program active when the tools requested
        # recording, before the next game reload.
        captured = tmp / "captured"
        captured.mkdir()
        shutil.copyfile(tmp / "next.wasm", captured / "game.wasm")
        result = subprocess.run([pen, "run", captured, "--assets", assets,
                                 "--size", "960x640", "--replay", tmp / "browser.penrec"],
                                capture_output=True, text=True, timeout=20)
        assert result.returncode == 0 and "frames=5 " in result.stdout, (result.stdout, result.stderr)
        subprocess.run([pen, "run", captured, "--assets", assets, "--frames", "2",
                        "--script", "load=" + str(tmp / "browser.save")], check=True, timeout=20)
    finally:
        server.terminate()
        server.wait(timeout=15)
        server.stderr.close()
    print("[PASS] browser development server and compiler watcher")
