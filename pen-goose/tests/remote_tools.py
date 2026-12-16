"""Control a real Pen session through the dev tools protocol."""
from pathlib import Path
from contextlib import contextmanager
import json
import os
import re
import select
import signal
import socket
import struct
import subprocess
import tarfile
import time

from services import frame_header, make_guest, packet, recorded_events


def counter_guest(game, *, declarations='', on_frame='', frame=None):
    """Snapshot one incrementing section and unsorted Ink tuning overrides."""
    assets = game / "assets"
    assets.mkdir(parents=True)
    (assets / "catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    (assets / "saved.json").write_text('{"format":"ink-persist-v1"}')
    wasm = counter_module(declarations, on_frame, frame)
    subprocess.run(["wat2wasm", "--debug-names", "-", "-o", game / "game.wasm"], input=wasm, text=True, check=True)


def counter_module(declarations="", on_frame="", frame=None):
    snapshot = [3, 5678, 1, 2, 20, 1, 0, 1, 0, 11, 1, 2, 6, 9137654, 1, 11175412, 7, 9137654, 3]
    return f"""(module
      (import "pen:guest/1" "exchange" (func $exchange (param i32) (result i32)))
      (memory (export "memory") 2)
      {declarations}
      (func (export "pen:allocate") (param i32) (result i32) i32.const 32768)
      (data (i32.const 4) "{packet([4670544, 2, 1, 0])}")
      (data (i32.const 32) "{packet([1])}")
      (data (i32.const 64) "{packet([4])}")
      (data (i32.const 512) "{packet([2, *frame] if frame else [2, *frame_header()])}")
      (data (i32.const 4096) "{packet(snapshot)}")
      (func (export "pen:main")
        (local $reply i32) (local $op f32) (local $request i32)
        (local.set $reply (i32.const 4))
        (loop $next
          (local.set $request (call $exchange (local.get $reply)))
          (local.set $op (f32.load offset=8 (local.get $request)))
          (if (f32.eq (local.get $op) (f32.const 0)) (then return))
          (local.set $reply (i32.const 32))
          (if (f32.eq (local.get $op) (f32.const 2)) (then
            (f32.store (i32.const 4132) (f32.add (f32.load (i32.const 4132)) (f32.const 1)))
            {on_frame}
            ;; Keep the clear color valid after 256 frames while the saved counter keeps growing.
            (f32.store (i32.const 728) (f32.div
              (f32.convert_i32_u (i32.and (i32.trunc_f32_u (f32.load (i32.const 4132))) (i32.const 255)))
              (f32.const 256)))
            (local.set $reply (i32.const 512))))
          (if (f32.eq (local.get $op) (f32.const 3)) (then
            (local.set $reply (i32.const 4096))))
          (if (f32.eq (local.get $op) (f32.const 4)) (then
            (f32.store (i32.const 4132) (f32.load offset=40 (local.get $request)))
            (local.set $reply (i32.const 64))))
          br $next)))"""


@contextmanager
def paused_game(pen, game, *mode, desktop=False):
    cmd = (
        [Path(pen).with_name("play"), "--game", str(game)] if desktop else [pen, "run", str(game), "--headless"]
    )
    proc = subprocess.Popen(
        [
            *cmd,
            *mode,
            "--size",
            "320x240",
            "--history",
            "--devtools-listen",
            "127.0.0.1:0",
        ],
        start_new_session=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        assert select.select([proc.stderr], [], [], 30)[0]
        line = proc.stderr.readline()
        address = re.search(r"127\.0\.0\.1:\d+", line)
        assert address, line

        def request(*args, fail=False):
            r = subprocess.run(
                [pen, "remote", address.group(), *map(str, args)],
                text=True,
                check=False,
                capture_output=True,
                timeout=15,
            )
            assert bool(r.returncode) == fail, r
            return r.stdout.strip()

        assert request("pause") == "ok 0"
        yield request
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGTERM)
        proc.communicate(timeout=10)


def check_development_history(pen, scratch):
    """Replaying old input must use the current code, even across a checkpoint."""
    project = Path(scratch) / "rebuilt"
    work = project / "work"
    work.mkdir(parents=True)
    (work / "build").write_text("1")
    counter_guest(project / "src")
    target = project / ".pen/runtime/game.wasm"
    target.parent.mkdir(parents=True)
    (project / "src/game.wasm").replace(target)
    (project / "pen.json").write_text('{"name":"test","title":"Test"}')
    counter_guest(project / "next", on_frame="""
        (f32.store (i32.const 4132) (f32.add (f32.load (i32.const 4132)) (f32.const 1)))""")
    with paused_game(pen, project, "--dev-session", work) as request:
        def position():
            return int(dict(line.split() for line in request().splitlines())["position"])

        def value():
            return int(request("state", "20").split()[-1])

        def reach(at):
            deadline = time.monotonic() + 8
            while (current := position()) != at:
                assert time.monotonic() < deadline, (current, at)
                time.sleep(.025)

        start = position()
        initial = value() - start
        checkpoint = (start // 30 + 1) * 30
        change = checkpoint + 8
        request("step", change - start)
        reach(change)
        assert value() == initial + change
        (project / "next/game.wasm").replace(target)
        (work / "build").write_text("2")
        deadline = time.monotonic() + 8
        while value() == initial + change:
            assert time.monotonic() < deadline
            time.sleep(.025)
        assert position() == change and value() == initial + change + 2
        request("step", 4)
        reach(change + 4)
        assert value() == initial + change + 10
        # Rewind from the last checkpoint made by the original build.
        request("seek", checkpoint + 11)
        reach(checkpoint + 11)
        assert value() == initial + checkpoint + 2 * 11, value()
        # Seek behind the previous build's checkpoint and then
        # re-run forward. No checkpoint made after the branch is valid.
        for at in (8, checkpoint + 11, checkpoint + 1):
            assert request("seek", at) == "ok 0"
            reach(at)
            assert value() == initial + 2 * at, (at, value(), initial)
        # Unlike a replay= script step, the service clamps negative
        # durations to zero and replays from the latest checkpoint.
        assert request("replay", "-0.1") == "ok 0"
        assert request("pause") == "ok 0"
        assert request("replay", 0) == "ok 0"
    print("[PASS] new program rewinds through old inputs and discards stale checkpoints")


def message(i, op, a=0, b=0, c=0, d=0):
    return struct.pack("<I8f", 8, i, 5, op, a, b, c, d, 0)


def answer(stream, i):
    size, = struct.unpack("<I", stream.read(4))
    lanes = struct.unpack(f"<{size}f", stream.read(size * 4))
    assert lanes[:2] == (i, 0) and lanes[3] == size - 4, lanes
    return lanes[2], lanes[4:]


def check_compiler_log(pen, scratch):
    """Page the same diagnostics that a developer gets in a local bug report."""
    root = Path(scratch) / "build log"
    project = root / "example"
    root.mkdir()
    subprocess.run([pen, "new", project, "--plugin", "sample", "--entry", "src/input.bin"],
                   check=True, capture_output=True)
    (project / "src/assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    make_guest(root, [])
    (root / "game.wasm").rename(project / "src/input.bin")
    # Overflow the 2,000-line history twice, then force a page boundary
    # on either side of one line longer than a whole service answer.
    source = Path(__file__).with_name("compiler.wat").read_text()
    colored = "\x1b[31mcafé\x1b[0m".encode()
    encoded = "".join(f"\\{c:02x}" for c in colored)
    start = '  (func (export "pen:plugin/compiler@0.4.0#[static]session.open")'
    source = source.replace(start, f"""
  (data (i32.const 3122) "{encoded}done")
  (func $diagnostics (local $n i32)
    i32.const 4100 local.set $n
    loop
        i32.const 0 i32.const 3122 i32.const {len(colored)} call $log
        local.get $n i32.const 1 i32.sub local.tee $n br_if 0
    end
    i32.const 1 i32.const 3122 i32.const {len(colored)} call $log
    i32.const 1000000 i32.const 120 i32.const 25000 memory.fill
    i32.const 0 i32.const 1000000 i32.const 25000 call $log
    i32.const 0 i32.const {3122+len(colored)} i32.const 4 call $log)
""" + start)
    check = "global.get $testing global.get $released i32.or if unreachable end"
    source = source.replace(check, check + " call $diagnostics", 1)
    subprocess.run(["wat2wasm", "-", "-o", root / "sample.wasm"], input=source, text=True, check=True)
    cmd = [pen, "run", "--project", project, "--headless", "--size", "160x128"]
    env = {**os.environ, "PEN_PLUGINS": str(root)}
    output = root / "build.log"
    with output.open("wb") as stream:
        process = subprocess.Popen([*cmd, "--frames", "900", "--devtools-listen", "127.0.0.1:0"],
                                   stdout=stream, stderr=stream, start_new_session=True, env=env)
        try:
            end = time.monotonic() + 30
            while time.monotonic() < end and process.poll() is None:
                addr = re.search(rb"dev tools listen on 127\.0\.0\.1:(\d+)", output.read_bytes())
                if addr:
                    break
                time.sleep(.025)
            else:
                raise AssertionError(output.read_bytes()[-256:])
            with socket.create_connection(("127.0.0.1", int(addr[1])), timeout=10) as sock, sock.makefile("rb") as reader:
                def page(cursor):
                    sock.sendall(message(1, 0, cursor))
                    serial, values = answer(reader, 1)
                    lines = []
                    at = 0
                    while at < len(values):
                        end = at + 3 + int(values[at + 2])
                        text = "".join(chr(int(c)) for c in values[at+3:end])
                        lines.append((*values[at:at+2], text))
                        at = end
                    assert at == len(values)
                    return serial, lines

                cursor, lines = 0, []
                while True:
                    following, current = page(cursor)
                    if not current:
                        assert following == cursor
                        break
                    assert following > cursor and following < 4110
                    lines.extend(current)
                    cursor = following
                assert len(lines) == 2000 and cursor == 4104
                assert lines[:-4] == [(1, 0, "café")] * 1996
                assert lines[-4:-1] == [(1, 1, "café"), (1, 0, "x" * 11997), (1, 0, "done")]
                assert lines[-1][2].startswith("plugins: game compiled (")
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGTERM)
            process.wait(10)
    subprocess.run([*cmd, "--script", "wait=3 report=sample.penbug"], cwd=root,
                   env=env, capture_output=True, timeout=30, check=True)
    with tarfile.open(root / "sample.penbug") as report:
        log = report.extractfile("log.txt").read().decode().splitlines()
        assert log[:1997] == ["café"] * 1997
        assert log[1997:1999] == ["x" * 25000, "done"]
        summary = report.extractfile("report.txt").read()
        assert b"frames: 3" in summary and b"system: " in summary and b"at frame 3" in summary
    print("[PASS] compiler levels, Unicode, colour removal, retention, whole-line pagination and bug reports")


def check_remote(pen, scratch, *, client=None, mode=()):
    game = Path(scratch) / "counter"
    rec = game / "run.penrec"
    counter_guest(game)
    src = game / "src"
    src.mkdir()
    original = ('{"tunables":[\n'
                '  {"name":"camera.zoom_speed","min":0,"max":5,"default":0.2},\n'
                '  {"name":"volume","min":0,"max":1,"default":0.4},\n'
                '  {"name":"alpha","min":0,"max":20,"default":0.5}\n]}\n')
    declarations = src / "tunables.json"
    declarations.write_text(original)
    library = src / "tunable_presets.json"
    library.write_text('{"presets":{"quick":{"volume":5,"alpha":1.5},"odd":{"alpha":1,"gone":0}}}')
    proc = subprocess.Popen([pen, "run", game, *mode, "--size", "320x240", "--frames", "240",
                             "--history", "--devtools-listen", "127.0.0.1:0", "--record-input", rec],
                            start_new_session=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True)
    try:
        assert select.select([proc.stderr], [], [], 30)[0]
        line = proc.stderr.readline()
        match = re.search(r"127\.0\.0\.1:(\d+)", line)
        assert match, line
        address = match.group()

        def run(*args, fail=False):
            r = subprocess.run([client or pen, "remote", address, *args], capture_output=True,
                               text=True, timeout=15)
            assert (r.returncode != 0) == fail, r
            return r.stdout.strip()

        assert run("pause") == "ok 0"
        details = dict(line.split() for line in run().splitlines())
        assert details["paused"] == "1" and details["width"] == "320", details
        assert details["history"] == "1", details
        start = int(details["position"])
        assert run("history") == "ok 0"
        assert run("tuned") == "ok 0: 9137654 3 11175412 7"
        assert run("preset_save", "--text", '\u3000élite "A"\u00a0') == "ok 3"
        saved = json.loads(library.read_bytes())["presets"]
        assert saved['élite "A"'] == {"alpha": 3, "volume": 0.4, "camera.zoom_speed": 5}
        assert run("presets").splitlines() == ["odd", "quick", 'élite "A"']
        assert run("bake", "11175412") == "ok 0"
        assert declarations.read_text() == original.replace("0.2", "5")
        assert run("preset_load", "--text", "odd", fail=True) == "failed"
        value = int(run("state", "20").split()[-1])
        assert run("packets", "1") == "ok 0"

        # Split one request across polls, and send two others together. The
        # watch is local to this connection. The CLI uses different clients.
        with socket.create_connection(("127.0.0.1", int(match[1])), timeout=10) as sock, sock.makefile("rb") as stream:
            def read(i):
                return answer(stream, i)[1]

            sock.sendall(message(0, 1, 1))
            read(0)  # Enable measurement before the game resumes.
            watch = message(1, 21, 20, 0, 3, value+3)
            sock.sendall(watch[:5])
            time.sleep(.05)
            sock.sendall(watch[5:] + message(2, 5))
            assert read(1)[-2:] == (value, -1)
            assert not read(2)
            for i in range(3, 18):
                sock.sendall(message(i, 21, -2))
                current, paused = read(i)[-2:]
                if paused >= 0:
                    break
            assert (current, paused) == (value+4, start+4), (current, paused)
            sock.sendall(message(18, 1, 1) + message(19, 1, 1))
            frame = read(18)
            assert all(ms >= 0 for ms in frame[1:11]) and frame[10] > 0, frame
            assert frame[1] == frame[2] and abs(sum(frame[2:10]) - frame[10]) < .1, frame
            assert read(19)[1:12] == (-1,) * 11  # No new tick while paused.
        assert run("packets", "1").startswith("ok 4:")
        diff = run("packet_diff", str(start+1), str(start+3))
        triples = list(map(int, diff.split(": ")[1].split()))
        assert len(triples) == 48 and triples[9:12] == [1, 1, 1], diff
        assert sum(triples[2::3]) == 1, diff
        assert run("state_diff", "0").split(": ")[1].startswith("20 1 1 1 0 ")
        assert run("rewind", "0.04") == "ok 0"
        assert run("state", "20") == f"ok 1: {value+1}"
        assert run("step", "2") == "ok 0"
        assert run("state", "20") == f"ok 1: {value+3}"
        assert run("seek", str(start+4)) == "ok 0"
        assert run("state", "20") == f"ok 1: {value+4}"
        assert run("seek", str(start+2)) == "ok 0"
        assert run("preset_load", "--text", "quick") == "ok 2"
        assert run("play") == "ok 0"
        stdout, stderr = proc.communicate(timeout=30)
        assert not proc.returncode, (stdout, stderr)
        # Loading the bad preset must leave no partial tune. The complete
        # set appears in name order on the first new tick after the seek.
        tunes = [(i, e[1], e[2]) for i, events in enumerate(recorded_events(rec)) for e in events if e[0] == 11]
        assert tunes == [(start+2, 9137654, 1.5), (start+2, 14707105, 1)], tunes
        print("[PASS] preset snapshots, selective bake and atomic tune events after seeking")
        replay = subprocess.check_output([pen, "run", game, *mode, "--replay", rec],
                                         text=True, timeout=30)
        assert re.search(r"fnv1a=\w+", stdout)[0] in replay, (stdout, replay)
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGTERM)
        proc.wait(timeout=10)
        proc.stdout.close()
        proc.stderr.close()
    print("[PASS] remote frame controls, partial messages, watches, snapshots and retained input")


def check_capture(pen, scratch, mode=()):
    """Recording while paused validates once and does not advance the game."""
    from images import shot_pixels

    game = Path(scratch) / "paused captures"
    counter_guest(game)
    # Captures and exported files do not require a language state adapter.
    (game / "assets/saved.json").unlink()
    shots = game / ".pen/shots"
    shots.mkdir(parents=True)
    (shots / "title.png").write_bytes(b"named")
    for i in range(50):
        (shots / f"{i:04d}.png").touch()
    proc = subprocess.Popen([pen, "run", str(game), "--headless", *mode, "--size", "320x240",
                             "--history", "--devtools-listen", "127.0.0.1:0"],
                            start_new_session=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        assert select.select([proc.stderr], [], [], 30)[0]
        address = re.search(r"127\.0\.0\.1:\d+", proc.stderr.readline())[0]

        def request(*args):
            return subprocess.check_output([pen, "remote", address, *args], text=True, timeout=15).strip()

        def status():
            return dict(line.split() for line in request("frame").splitlines())

        def step(n):
            target = int(status()["position"]) + n
            assert request("step", str(n)) == "ok 0"
            for _ in range(80):
                if int(status()["position"]) == target:
                    return
            raise AssertionError(status())

        request("pause")
        step(3)
        start = int(status()["position"])
        def export(name):
            result = request("export", "--text", name)
            destination = game / ".pen/exports" / f"{name}.save"
            text = "".join(chr(int(c)) for c in result.split(": ")[1].split())
            assert text == f"export requested for {destination}", text
            status()  # Wait for the boundary at which the export is written.
            data = destination.read_bytes()
            assert data[:8] == b"GDEVSAVE"
            return int(struct.unpack_from("<f", data, 48)[0])

        old = export("original")
        request("shot")
        assert request("record") == "ok 0"
        assert int(status()["recording"]) == start
        assert export("after record") == old
        assert not (shots / "0000.png").exists() and (shots / "title.png").read_bytes() == b"named"
        shot, = shots.glob("????????-??????-???.png")
        assert shot_pixels(shot)[0] == old
        step(38)
        assert request("seek", str(start+3)) == "ok 0"
        assert export("rewound") == old+3
        step(2)
        assert request("record") == "ok 0"
        assert status()["recording"] == "-1"
        clip, = (game / ".pen/recordings").glob("*.penrec")
        raw = clip.read_bytes()
        assert len(raw) == 260 and struct.unpack_from("<f", raw, 48)[0] == old
        # The first input is restored and continues the clock. The other
        # four are ordinary ticks. Nothing after the new cursor survives.
        for i in range(5):
            n, dt, w, h, count, state, restored, loads = struct.unpack_from("<I5fII", raw, 100+i*32)
            assert (n, w, h, count, state, restored, loads) == (5, 320, 240, 0, 0, int(i == 0), 0)
            assert abs(dt - 1/60) < 1e-8
        guest = ["--aot"] if "--aot" in mode else []
        report = subprocess.check_output([pen, "diverge", clip, "--game", game, *guest], text=True, timeout=30)
        assert "IDENTICAL across all 5 frames" in report
        # Going back before the start closes the recording at the old cursor.
        named = game / "second capture.penrec"
        assert request("record", "--text", str(named)) == "ok 0"
        step(2)
        assert request("seek", str(start)) == "ok 0"
        assert status()["recording"] == "-1"
        assert len(list(recorded_events(named))) == 2
        step(38)
        assert request("record", "--text", str(named)) == "ok 0"
        assert request("import", "--text", "original.save").startswith("ok 0:")
        assert int(status()["position"]) == start+39
        assert export("loaded") == old+1
        step(3)
        assert request("record") == "ok 0"
        assert export("after step") == old+4
        # The load belongs to the recording even after removing the file.
        (game / ".pen/exports/original.save").unlink()
        report = subprocess.check_output([pen, "diverge", named, "--game", game, *guest], text=True, timeout=30)
        assert "IDENTICAL across all 4 frames" in report
        print("[PASS] opaque exports, paused import and self-contained load replay", *mode)
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGTERM)
        proc.communicate(timeout=10)
    print("[PASS] paused screenshot, retention, mid-session record, seek and replay", *mode)


def check_overlay(pen, scratch, mode=()):
    """A second guest can pause the game while its own sprites keep changing."""
    from mesh import make_frames
    from images import VERTEX, shot_pixels

    game = Path(scratch) / "tools-checkout"
    counter_guest(game)
    assets = game / "assets"
    (assets / "catalog.json").write_text('{"meshes":[],"materials":["flat.json"],"sounds":[]}')
    (assets / "flat.json").write_text('{"shader":"flat.wgsl","color":[1,1,1,1],"lighting":"unlit"}')
    (assets / "flat.wgsl").write_text(
        VERTEX + "@fragment fn fragment(c: Corner) -> @location(0) vec4f { return c.color; }"
    )
    tools = game / ".pen/runtime"
    tools.mkdir(parents=True)

    def picture(rgb, operation):
        header = frame_header()
        header[8] = 1
        header[161:163] = [1, 8]
        sprite = [0, 0, 8, 8, 0, 0, 1, 1, *rgb, 1, 0, 0, 0, 0, 0]
        return header + sprite + [9, 5, operation, 0, 0, 0, 0, 0]

    make_frames(tools, picture([1, 0, 0], 1), picture([0, 1, 0], 4), picture([0, 0, 1], 5))
    (tools / "game.wasm").rename(tools / "devtools.wasm")
    cmd = [pen, "run", "--game", game, *mode, "--size", "64x64"]
    plain = game / "plain.penrec"
    tracked = game / "tracked.penrec"
    subprocess.run([*cmd, "--frames", "2", "--record-input", plain], check=True, capture_output=True)
    run = subprocess.run([*cmd, "--overlay", "--shots", game, "--record-input", tracked,
                          "--script", "overlay=/help overlay-shot=paused shot=clean",
                          "--shot", game / "final.png", "--overlay-shot", game / "tools.png"],
                         capture_output=True, text=True, timeout=30)
    assert run.returncode == 0 and "frames=2 " in run.stdout, (run.stdout, run.stderr)
    assert tracked.read_bytes() == plain.read_bytes()
    assert shot_pixels(game / "paused.png")[:4] == bytes([0, 255, 0, 255])
    assert shot_pixels(game / "tools.png")[:4] == bytes([0, 0, 255, 255])
    assert shot_pixels(game / "clean.png") == shot_pixels(game / "final.png")
    assert shot_pixels(game / "clean.png")[:4] != bytes([0, 0, 255, 255])
    assert not (game / ".pen/devtools.state").exists()
    print("[PASS] isolated console, paused overlay capture, clean screenshot and unaffected game recording", *mode)

    # A focused textbox consumes keys and text. The dialog also owns
    # pointer events inside it, but a move outside still reaches the game.
    dialog = [1, 0, 10, 0, 0, 32, 32, 0, 0] + [0] * 15
    textbox = [2, 1, 22, 0, 0, 24, 16, 1, 1] + [0] * 15
    make_guest(tools, [], ui=[dialog, textbox])
    (tools / "game.wasm").replace(tools / "devtools.wasm")
    script = "key=KeyA type=abc move=8,8 wheel=8,8,2 move=720,630"
    subprocess.run([*cmd, "--overlay", "--record-input", tracked, "--script", script],
                   check=True, capture_output=True, timeout=30)
    frames = list(recorded_events(tracked))
    kinds = [int(e[0]) for frame in frames for e in frame]
    assert kinds.index(7) < kinds.index(8)  # Focus lost before the first asset notification.
    assert not set(kinds).intersection({1, 2, 6, 20, 21}), frames
    moves = [e[2:4] for frame in frames for e in frame if e[0] == 5]
    assert len(moves) == 1 and abs(moves[0][0] - 48) < 1e-4 and abs(moves[0][1] - 42) < 1e-4, frames
    print("[PASS] scripted keyboard, text, wheel and pointer input routed through a focused dialog", *mode)
