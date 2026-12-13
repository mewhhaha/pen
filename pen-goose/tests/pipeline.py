"""Check the published asset files, the Rust store layout and live editing."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import time

from images import png, shot_pixels


def assets(pen, root, *args, error=None):
    cmd = [pen, "assets", "--project", root, "--cache", root / ".cache", *args]
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
    if error is None:
        assert p.returncode == 0, p
    else:
        assert p.returncode != 0 and error in p.stderr, p
    return p.stderr


def atlas_check(pen, root):
    root.mkdir()
    step = {"recipe": "icons", "builtin": "atlas", "sources": ["*.png"],
            "outputs": ["out/icons*", "out/frames.sq"],
            "options": {"out": "out/icons", "squid": "out/frames.sq", "maxSize": 8, "extrude": 2}}
    (root / "pipeline.json").write_text(json.dumps({"recipes": [step]}))
    orange = bytes((255, 100, 40, 255))
    green = bytes((10, 255, 20, 200))
    (root / "a-1.png").write_bytes(png(4, 3, 8, 6, b"\0"*17 + b"\0"*5 + orange + green + b"\0"*21))
    (root / "8.png").write_bytes(png(2, 1, 8, 6, b"\0"*9))
    assert "2 sprites in 2 pages" in assets(pen, root)
    atlas = json.loads((root / "out/icons.atlas.json").read_bytes())
    clear, sprite = atlas["sprites"]
    assert clear["name"] == "_8" and clear["width"] == clear["height"] == 1
    assert sprite == {"name": "a_1", "source": "a-1.png", "page": 0, "x": 2, "y": 2, "width": 2, "height": 1,
                      "u0": .25, "v0": .25, "u1": .5, "v1": .375, "trimX": 1, "trimY": 1,
                      "sourceWidth": 4, "sourceHeight": 3}
    assert "const a_1 = $Frame { page: 0, u0: 0.250000" in (root / "out/frames.sq").read_text()
    row = orange*3 + green*3 + bytes(8)
    assert shot_pixels(root / "out/icons.png") == row*5 + bytes(96)
    assert not any(shot_pixels(root / "out/icons_1.png"))
    (root / "a_1.png").write_bytes((root / "a-1.png").read_bytes())
    assets(pen, root, error="both be called")
    print("[PASS] atlas packing, alpha trims, repeated edges, page splits, coordinates and duplicate names")


def check_clean(pen, tmp):
    home = Path(tmp) / "temporary home"
    base = home / "cache volume"
    directory = base / "pen"
    custom = home / "manual assets"
    env = dict(os.environ, HOME=str(home), XDG_CACHE_HOME=str(base), PEN_ASSET_CACHE=str(custom))
    preserved = [custom, directory / "other", directory / "packages", home / ".local/share/game"]
    for path in preserved:
        path.mkdir(parents=True)
        (path / "keep").write_text("unchanged")
    for name in ("wasm", "components", "programs", "plugins", "pipelines", "meshlets",
                 "assets", "tmp", "wtime-aot", "web-hosts"):
        bucket = directory / name / ".nested directory"
        bucket.mkdir(parents=True)
        (bucket / "cache").write_bytes(b"0"*100000)
    assert subprocess.run([pen, "clean", str(base)], env=env, capture_output=True).returncode != 0
    for size in ("1.0", "0.0"):
        result = subprocess.run([pen, "clean"], env=env, text=True, capture_output=True, timeout=30)
        assert result.returncode == 0 and f"{size} MB freed" in result.stderr, result
        assert {file.name for file in directory.iterdir()} == {"other", "packages"}
        assert all((path / "keep").read_text() == "unchanged" for path in preserved)
    print("[PASS] clean preserves package versions, custom asset stores and user data")


def check_pipeline(pen, tmp):
    check_clean(pen, tmp)
    atlas_check(pen, Path(tmp) / "atlas")
    root = Path(tmp) / "recipe checkout"
    (root / "in/sub").mkdir(parents=True)
    (root / "out").mkdir()
    first = {"recipe": "first", "sources": ["in/**/*.txt"], "outputs": ["out/a.dat"]}
    second = {"recipe": "second", "sources": ["out/?.dat"], "outputs": ["out/result"]}
    missing = {"recipe": "missing", "sources": [], "requires": ["absent-pen-test-program"]}
    manifest = root / "pipeline.json"
    manifest.write_text(json.dumps({"recipes": [second, first, missing]}))
    (root / "Justfile").write_text("""first:
    cat in/one.txt in/sub/two.txt >out/a.dat
    echo first >>count
second:
    tr a-z A-Z <out/a.dat >out/result
    echo second >>count
missing:
    exit 1
""")
    (root / "in/one.txt").write_bytes(b"one")
    two = root / "in/sub/two.txt"
    two.write_bytes(b"two")
    assert "3 not in the cache" in assets(pen, root, "--check")
    report = assets(pen, root)
    assert "2 built, 1 skipped" in report
    count, output = root / "count", root / "out/result"
    assert count.read_text() == "first\nsecond\n" and output.read_bytes() == b"ONETWO"
    (root / "in/.temporary.txt").write_bytes(b"ignored")
    assert "2 up to date" in assets(pen, root, "--check", "--only", "second", "--only", "first")
    output.write_bytes(b"wrong")
    assets(pen, root, "--check", error="out of date: out/result")
    assert output.read_bytes() == b"wrong"
    assert "1 outputs restored" in assets(pen, root, "--only", "second")
    assert output.read_bytes() == b"ONETWO"
    two.write_bytes(b"three")
    assert "2 built" in assets(pen, root)
    assert output.read_bytes() == b"ONETHREE"
    two.write_bytes(b"two")
    assert "2 restored from the cache" in assets(pen, root)
    assert count.read_text() == "first\nsecond\n"*2 and output.read_bytes() == b"ONETWO"
    # Expire the previous version, leaving all referenced objects intact.
    cache = root / ".cache"
    records = cache / "records/steps"
    for record in records.glob("*.json"):
        entry = json.loads(record.read_text())
        obj = entry["outputs"][0]
        digest = obj["digest"]
        content = (cache / "objects" / digest[:2] / digest).read_bytes()
        assert hashlib.sha256(content).hexdigest() == digest
        if b"three" in content.lower():
            os.utime(record, (1, 1))
    assert "pruned" in assets(pen, root, "--only", "first")
    assert len(list(records.glob("*.json"))) == len(list((cache / "objects").glob("*/*"))) == 2
    assert "2 up to date" in assets(pen, root, "--check")
    digest = hashlib.sha256(b"ONETWO").hexdigest()
    (cache / "objects" / digest[:2] / digest).write_bytes(b"damage")
    output.write_bytes(b"keep")
    assets(pen, root, "--only", "second", error="damaged object")
    assert output.read_bytes() == b"keep"
    assets(pen, root, "--only", "ghost", error="no step ghost")
    first["sources"].append("out/result")
    manifest.write_text(json.dumps({"recipes": [first, second]}))
    assets(pen, root, error="cycle")
    print("[PASS] pipeline dependencies, cache checks and restores, expiry, damaged objects, missing tools and cycles")
    watch_assets(pen, Path(tmp) / "watched recipes")


def watch_assets(pen, root):
    root.mkdir()
    # The first edit can be followed by another while the recipe is busy.
    (root / "Justfile").write_text("""transform:
    cp source stage
    echo running >>calls
    while [ -e hold ]; do sleep 0.03; done
    mv stage intermediate
publish:
    cp intermediate result
""")
    (root / "pipeline.json").write_text(json.dumps({"recipes": [
        {"recipe": "publish", "sources": ["intermediate"], "outputs": ["result"]},
        {"recipe": "transform", "sources": ["source"], "outputs": ["intermediate"]},
    ]}))
    src, result, log, hold = (root / name for name in ("source", "result", "log", "hold"))
    src.write_text("before")
    hold.touch()

    def until(done):
        end = time.monotonic()+15
        while session.poll() is None and time.monotonic() < end:
            if done():
                return
            time.sleep(.04)
        raise AssertionError(log.read_text())

    with log.open("wb") as stream:
        session = subprocess.Popen([pen, "assets", "--watch", "--project", root, "--cache", root / ".cache"],
                                   stdout=stream, stderr=stream)
        try:
            until(lambda: "watching 2 recipes" in log.read_text())
            src.write_text("first edit")
            until(lambda: (root / "calls").exists())
            src.write_text("second edit")
            hold.unlink()
            until(lambda: result.exists() and result.read_text() == "second edit")
            src.write_text("second edit")
            time.sleep(.75)
            assert (root / "calls").read_text() == "running\nrunning\n", log.read_text()
            assert "up to date" not in log.read_text()
        finally:
            hold.unlink(missing_ok=True)
            session.terminate()
            session.wait(timeout=10)
        assert session.returncode == 0, log.read_text()
    assert "2 up to date" in assets(pen, root, "--check")
    print("[PASS] live pipeline follows in-flight edits, triggers readers and ignores identical rewrites")
