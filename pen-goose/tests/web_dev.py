"""Run a real plugin watcher, local development server and browser."""
import json
from pathlib import Path
import re
import select
import subprocess
import time
from urllib.error import HTTPError
from urllib.request import Request, urlopen

from dev import counter
from images import VERTEX


def check_web_dev(pen, tmp, gpu=False):
    project = tmp / "web project"
    subprocess.run([pen, "new", project, "--plugin", "sample", "--entry", "src/input.bin"], check=True)
    subprocess.run(["wat2wasm", Path(__file__).with_name("compiler.wat"), "-o", project / "sample.wasm"],
                   check=True)
    config = project / "pen.json"
    manifest = json.loads(config.read_text())
    manifest["plugins"] = {"sample": {"wasm": "sample.wasm"}}
    config.write_text(json.dumps(manifest))
    src = project / "src"
    program = counter(tmp, sprite=True)
    assets = src / "assets"
    (assets / "catalog.json").write_text(json.dumps({
        "meshes": [], "materials": ["fill.material.json"], "sounds": []}))
    (assets / "fill.material.json").write_text(json.dumps({
        "shader": "fill.wgsl", "lighting": "unlit", "color": [1]*4}))
    (assets / "fill.wgsl").write_text(VERTEX +
        "@fragment fn fragment(c: Corner) -> @location(0) vec4f { return vec4f(1,0,0,1); }")

    (src / "input.bin").write_bytes(program)
    (tmp / "next.wasm").write_bytes(counter(tmp, version=2, sprite=True))
    (tmp / "refuse.wasm").write_bytes(counter(tmp, version=3, refuse=True, sprite=True))
    (src / "assets/a b.png").write_bytes(b"fixture")
    tunables = src / "tunables.json"
    original = ('{ "tunables": [\n'
                '  {"name":"camera.zoom_speed", "min":0, "max":2, "default": 0.001, "step":0.001},\n'
                '  {"name":"gravity", "min":-20, "max":0, "default": -10}\n'
                ']}\n')
    tunables.write_text(original)
    log = b""
    options = ["--gpu"] if gpu else []
    server = subprocess.Popen([pen, "web", "--project", src, "--port", "0", *options], stderr=subprocess.PIPE)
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

        assert int(read("__pen/revision")) == 1
        assert read("game.wasm") == program
        assert read("catalog.json") == (src / "assets/catalog.json").read_bytes()
        assert read("assets/a%20b.png") == b"fixture"
        assert json.loads(read("assets/saved.json")) == {"format": "opaque"}
        assert b"game/src/assets/a b.png" in read("files.json")
        assert b"loadGoose" in read("")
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
    finally:
        server.terminate()
        server.wait(timeout=15)
        server.stderr.close()
    print("[PASS] browser development server and compiler watcher")
