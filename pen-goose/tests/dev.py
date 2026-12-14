"""Edit a game under a live compiler without using the desktop."""
import json
import os
from pathlib import Path
import re
import signal
import struct
import subprocess
import time

from services import frame_header, packet, recorded_events


def counter(tmp, version=1, schema=1, refuse=False, bad_frame=False, finish=False, sprite=False, picture=None, reject_at=None, stall_after=None):
    """The state counts all frame calls, including accepted validation frames."""
    header = frame_header(schema)
    header[19] = int(finish)
    if bad_frame:
        header[3] = 17
    if sprite:
        header[8] = 1
        header.extend([0, 0, 960, 640, 0, 0, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0])
    if picture:
        header = picture
    reject = ""
    if stall_after is not None:
        reject = f"""(if (f32.ge (local.get $count) (f32.const {stall_after}))
            (then (loop $spin (br $spin))))"""
    if reject_at is not None:
        # Count calls in this instance independently of restored live state.
        reject = f"""(local.set $calls (i32.add (local.get $calls) (i32.const 1)))
            (if (i32.ge_u (local.get $calls) (i32.const {reject_at}))
              (then (f32.store (i32.const {128 + 8 + 4*52}) (f32.const nan))))"""
    frame = [2, *header, 5260632, 1, 123, 2, version, 0]
    source = f"""(module
      (import "pen:guest/1" "exchange" (func $exchange (param i32) (result i32)))
      (memory (export "memory") 2)
      (func (export "pen:allocate") (param i32) (result i32) i32.const 32768)
      (data (i32.const 4) "{packet([4670544, 2, schema, 0])}")
      (data (i32.const 32) "{packet([1])}")
      (data (i32.const 64) "{packet([3, 0])}")
      (data (i32.const 80) "{packet([-1] if refuse else [4])}")
      (data (i32.const 128) "{packet(frame)}")
      (func (export "pen:main")
        (local $reply i32) (local $op f32) (local $count f32) (local $request i32)
        (local $calls i32)
        (local.set $reply (i32.const 4))
        (loop $next
          (local.set $request (call $exchange (local.get $reply)))
          (local.set $op (f32.load offset=8 (local.get $request)))
          (if (f32.eq (local.get $op) (f32.const 0)) (then return))
          (local.set $reply (i32.const 32))
          (if (f32.eq (local.get $op) (f32.const 2)) (then
            {reject}
            (local.set $count (f32.add (local.get $count) (f32.const 1)))
            (f32.store (i32.const {128 + 4*len(frame)}) (local.get $count))
            (local.set $reply (i32.const 128))))
          (if (f32.eq (local.get $op) (f32.const 3)) (then
            (f32.store (i32.const 72) (local.get $count))
            (local.set $reply (i32.const 64))))
          (if (f32.eq (local.get $op) (f32.const 4)) (then
            (local.set $count (f32.load offset=12 (local.get $request)))
            (local.set $reply (i32.const 80))))
          br $next)))"""
    module = Path(tmp) / "counter.wasm"
    subprocess.run(["wat2wasm", "-", "-o", module], input=source, text=True, check=True)
    return module.read_bytes()


def check_dev(pen, tmp, window=False, gpu=False):
    project = Path(tmp) / "edited game"
    subprocess.run([pen, "new", project, "--plugin", "sample", "--entry", "src/input.bin"], check=True)
    subprocess.run(["wat2wasm", Path(__file__).with_name("compiler.wat"), "-o", project / "sample.wasm"],
                   check=True)
    manifest = project / "pen.json"
    config = json.loads(manifest.read_text())
    config["plugins"] = {"sample": {"wasm": "sample.wasm"}}
    config["compiler"]["devtools"] = "src/tools.bin"
    tools = project / "src/tools.bin"
    tools.write_bytes(counter(tmp, version=7))
    manifest.write_text(json.dumps(config))
    source = project / "src/input.bin"
    authored = project / "authored.bin"
    if not window:
        authored.write_bytes(counter(tmp))
        (project / "Justfile").write_text("derive:\n    cp authored.bin src/input.bin\n")
        (project / "pipeline.json").write_text(json.dumps({"recipes": [
            {"recipe": "derive", "sources": ["authored.bin"], "outputs": ["src/input.bin"]},
        ]}))
    (project / "game.wasm").write_bytes(b"obsolete")
    log = Path(tmp) / "dev.log"
    rec = Path(tmp) / "dev.penrec"
    modes = [[]]
    if Path(pen).with_name("pen-guest").exists():
        modes.append(["--aot"])
    for mode in modes:
        source.write_bytes(counter(tmp))
        args = [pen, "dev", "--overlay", "--project", project / "src", "--size", "128x96", "--record-input", rec, *mode]
        live_recipe = not window and not mode
        if not window:
            args.append("--headless")
            if not live_recipe:
                args.append("--no-pipeline")
        if gpu:
            args.append("--gpu")

        def wait_for(needle, count=1):
            deadline = time.monotonic() + 15
            while session.poll() is None and time.monotonic() < deadline:
                if log.read_text().count(needle) >= count:
                    return
                time.sleep(0.04)
            raise AssertionError(log.read_text())

        with log.open("wb") as stream:
            env = dict(os.environ, PEN_ASSET_CACHE=str(project / ".pen/cache"))
            session = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=stream, start_new_session=True, env=env)
            try:
                wait_for("watching for changes", 2)
                if live_recipe:
                    wait_for("pipeline: watching 1 recipes")
                # Neither a game nor a console rebuild with identical Wasm
                # should disturb the active slots, recording or output files.
                for item, name in [(source, "game"), (tools, "devtools")]:
                    module = project / ".pen/runtime" / (name + ".wasm")
                    before = module.stat()
                    count = log.read_text().count("watching for changes")
                    item.touch()
                    wait_for("watching for changes", count + 1)
                    after = module.stat()
                    assert (before.st_ino, before.st_mtime_ns) == (after.st_ino, after.st_mtime_ns), log.read_text()
                source.write_bytes(b"?")
                wait_for("build rejected")
                source.write_bytes(counter(tmp, schema=2))
                wait_for("state schema changed")
                source.write_bytes(counter(tmp, refuse=True))
                wait_for("game refused")
                source.write_bytes(counter(tmp, bad_frame=True))
                wait_for("reload rejected", 3)
                (authored if live_recipe else source).write_bytes(counter(tmp, version=2))
                wait_for("game reloaded at frame")
                if live_recipe:
                    assert "assets: derive: built" in log.read_text()
                else:
                    assert "pipeline: watching" not in log.read_text()
                # A rejected console never exchanges the game slots or resets
                # their recording. A compatible edit can immediately follow it.
                tools.write_bytes(counter(tmp, version=8, schema=2))
                wait_for("devtools: reload rejected")
                tools.write_bytes(counter(tmp, version=9))
                wait_for("devtools: reloaded")
                source.write_bytes(counter(tmp, version=3, finish=True))
                stdout, _ = session.communicate(timeout=15)
                assert session.returncode == 0, log.read_text()
            finally:
                if session.poll() is None:
                    os.killpg(session.pid, signal.SIGKILL)
                    session.wait()
        report = log.read_text()
        activated = list(map(int, re.findall(r"game reloaded at frame (\d+)", report)))
        assert len(activated) == 2 and activated[1] > activated[0] > 0, report
        assert report.count("devtools: reloaded") == 1, report
        # The old guest advanced exactly once per real frame, plus startup
        # and two accepted validation frames. No rejected candidate leaked.
        assert struct.unpack_from("<If", rec.read_bytes(), 16) == (1, activated[1]+3), report
        replay = subprocess.run([pen, "run", project / ".pen/runtime/game.wasm", "--replay", rec],
                                text=True, capture_output=True, timeout=15)
        assert replay.returncode == 0, replay
        summary = report if window else stdout.decode()
        assert replay.stdout.split("fnv1a=")[1].split()[0] in summary, (summary, replay)
        print("[PASS] live reload, failed builds and restores, two replacements and replay", *mode)


def check_recovery(pen, tmp):
    """Update the same build markers as the checkout compiler."""
    project = Path(tmp) / "recovery"
    assets = project / "src/assets"
    assets.mkdir(parents=True)
    (assets / "catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    (project / "pen.json").write_text('{"name":"test","title":"Test"}')
    wasm = project / ".pen/runtime/game.wasm"
    wasm.parent.mkdir(parents=True)
    work = project / "work"
    work.mkdir()
    (work / "tools").write_text("0")
    log, trace, rec = (project / name for name in ("log", "trace", "game.penrec"))

    def publish(revision, **options):
        wasm.write_bytes(counter(tmp, version=revision, **options))
        marker = work / "revision"
        marker.write_text(str(revision))
        marker.replace(work / "build")

    for mode in ([[], ["--aot"]] if Path(pen).with_name("pen-guest").exists() else [[]]):
        publish(1, reject_at=3)
        args = [pen, "run", "--game", project, "--dev-session", work, "--headless", "--trace", trace,
                "--record-input", rec, *mode]
        with log.open("wb") as stream, subprocess.Popen(args, stdout=stream, stderr=stream) as session:
            def wait_for(needle):
                deadline = time.monotonic() + 15
                while needle not in log.read_text():
                    assert session.poll() is None and time.monotonic() < deadline, log.read_text()
                    time.sleep(.03)

            try:
                wait_for("game paused")
                publish(2, reject_at=1)
                wait_for("reload rejected")
                publish(3, finish=True)
                assert session.wait(timeout=15) == 0, log.read_text()
            finally:
                if session.poll() is None:
                    session.terminate()
        report = log.read_text()
        assert "header.clear.r at frame lane 52" in report and report.count("game paused") == 1, report
        assert "game reloaded at frame 1" in report and "frames=2 " in report and "rejected=1" in report, report
        assert len(trace.read_text().splitlines()) == 2, report
        # Startup, accepted tick, rejected tick, validation of the fixed build.
        assert struct.unpack_from("<If", rec.read_bytes(), 16) == (1, 4), report
        frames = list(recorded_events(rec))
        assert len(frames) == 1 and any(e[0] == 7 for e in frames[0]), frames
        print("[PASS] rejected live frame pauses until successful replacement, state and trace preserved", *mode)


def check_deadline(pen, scratch):
    """Stop a stalled call, restore from the last accepted input and reload."""
    cases = [([], 1), ([], 2)]
    if Path(pen).with_name("pen-guest").exists():
        cases.append((["--aot"], 2))
    for mode, ticks in cases:
        project = Path(scratch) / ("slow-aot" if mode else f"slow-{ticks}")
        assets = project / "src/assets"
        assets.mkdir(parents=True)
        (assets / "catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
        (project / "pen.json").write_text('{"name":"test","title":"Test"}')
        work = project / "work"
        work.mkdir()
        (work / "build").write_text("1")
        (work / "tools").write_text("0")
        wasm = project / ".pen/runtime/game.wasm"
        wasm.parent.mkdir(parents=True)
        wasm.write_bytes(counter(project, stall_after=ticks))
        good = counter(project, version=2, finish=True)
        log, rec, trace = (project / name for name in ("session.log", "resumed.penrec", "frames.trace"))
        args = [pen, "run", "--game", project, "--dev-session", work, "--headless", "--record-input", rec,
                "--trace", trace, *mode]
        with log.open("wb") as stream, subprocess.Popen(args, stdout=stream, stderr=stream, start_new_session=True) as proc:
            try:
                deadline = time.monotonic() + 14
                while "game paused" not in log.read_text():
                    assert proc.poll() is None and time.monotonic() < deadline, log.read_text()
                    time.sleep(.05)
                wasm.write_bytes(good)
                (work / "build").write_text("2")
                assert proc.wait(timeout=12) == 0, log.read_text()
            finally:
                if proc.poll() is None:
                    os.killpg(proc.pid, signal.SIGKILL)
        text = log.read_text()
        assert "deadline exceeded" in text and f"frames={ticks} " in text and "rejected=1" in text, text
        # The timed-out guest was discarded. Restore only accepted ticks and validate once.
        assert struct.unpack_from("<If", rec.read_bytes(), 16) == (1, ticks + 1), text
        assert len(trace.read_text().splitlines()) == ticks, text
        print(f"[PASS] timed-out tick {ticks} restores the last accepted state for live reload", *mode)


def check_dev_shaders(pen, tmp, bundle):
    """Run only on the isolated X server created by test_desktop.py."""
    from PIL import ImageGrab
    from images import VERTEX
    import shutil

    project = Path(tmp) / "shader checkout"
    subprocess.run([pen, "new", project, "--plugin", "sample", "--entry", "src/input.bin"], check=True)
    subprocess.run(["wat2wasm", Path(__file__).with_name("compiler.wat"), "-o", project / "sample.wasm"],
                   check=True)
    manifest = project / "pen.json"
    config = json.loads(manifest.read_text())
    config["plugins"] = {"sample": {"wasm": "sample.wasm"}}
    manifest.write_text(json.dumps(config))
    shutil.copyfile(Path(bundle) / "game.wasm", project / "src/input.bin")
    assets = project / "src/assets"
    shutil.copytree(Path(bundle) / "assets", assets, dirs_exist_ok=True)
    shader = assets / "fill.wgsl"
    def color(value):
        shader.write_text(VERTEX + "\n@fragment fn fragment(c: Corner) -> @location(0) vec4f { return vec4f("
                          + value + ",1.0); }\n")
    color("0.6,0.4,0.8")
    log = Path(tmp) / "shaders.log"
    def verify(rgb, marker):
        deadline = time.monotonic() + 15
        while session.poll() is None and time.monotonic() < deadline:
            if marker in log.read_text():
                screen = ImageGrab.grab(xdisplay=os.environ["DISPLAY"]).convert("RGB")
                if any(pixel == rgb and count > 100 for count, pixel in screen.getcolors(1 << 20)):
                    return
            time.sleep(0.05)
        raise AssertionError((rgb, marker, log.read_text()))

    args = [pen, "dev", "--project", project, "--gpu", "--size", "320x240"]
    if Path(pen).with_name("pen-guest").exists():
        args.append("--aot")
    with log.open("wb") as stream:
        session = subprocess.Popen(args, stderr=stream, start_new_session=True)
        try:
            verify((153, 102, 204), "watching for changes")
            shader.write_text("@vertex fn vertex( {")
            verify((153, 102, 204), "asset reload rejected")
            color("0.2,0.8,0.4")
            verify((51, 204, 102), "assets reloaded")
            assert "game reloaded" not in log.read_text(), log.read_text()
        finally:
            session.terminate()
            try:
                session.wait(timeout=10)
            except subprocess.TimeoutExpired:
                os.killpg(session.pid, signal.SIGKILL)
                session.wait()
                raise
    print("[PASS] live WGSL failure retains X11 pixels, next valid asset refreshes without restarting")
