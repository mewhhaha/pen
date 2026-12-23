"""Steer a development session the way an agent does, with `pen live`."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import signal
import struct
import subprocess
import time

from dev import counter
from edits import editor


def png_size(path):
    raw = Path(path).read_bytes()
    assert raw[:8] == b"\x89PNG\r\n\x1a\n", path
    return struct.unpack_from(">II", raw, 16)


def stop(session):
    if session.poll() is None:
        os.killpg(session.pid, signal.SIGTERM)
    try:
        session.wait(timeout=10)
    except subprocess.TimeoutExpired:
        os.killpg(session.pid, signal.SIGKILL)
        raise


@contextmanager
def running(pen, project, log):
    with log.open("wb") as stream:
        session = subprocess.Popen([pen, "dev", "--project", project, "--headless", "--size", "480x320", "--no-pipeline"],
                                   stdout=stream, stderr=stream, start_new_session=True)
        try:
            deadline = time.monotonic() + 20
            while not (project / ".pen/live/session").exists():
                assert session.poll() is None and time.monotonic() < deadline, log.read_text()
                time.sleep(.05)
            yield
        finally:
            stop(session)


def check_live(pen, tmp):
    root = Path(tmp) / "steered game"
    root.mkdir()
    project = root / "game"
    subprocess.run([pen, "new", project, "--plugin", "sample", "--entry", "src/input.bin"], check=True)
    subprocess.run(["wat2wasm", Path(__file__).with_name("compiler.wat"), "-o", project / "sample.wasm"], check=True)
    manifest = project / "pen.json"
    config = json.loads(manifest.read_text())
    config["plugins"] = {"sample": {"wasm": "sample.wasm"}}
    manifest.write_text(json.dumps(config))
    source = project / "src/input.bin"
    # Any input runs the next step of this game. The first is the player's
    # preferences, before a request can arrive.
    editor(root / "guest", [(None, ""), (51, "mark"), (None, "undo"), (153, "write")])
    good = (root / "guest/game.wasm").read_bytes()
    source.write_bytes(good)
    # Assets that finish loading would also count as input to this guest.
    (project / "src/assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    (project / "src/assets/scene.json").write_text('{"fields":["red"]}')
    text = project / "src/main.scene.json"
    scene = project / "src/main.scene"

    def live(*steps, ok=True, code=None):
        done = subprocess.run([pen, "live", "--project", project, "--timeout", "15", *steps],
                              capture_output=True, text=True, timeout=30)
        assert done.returncode == (code if code is not None else 0 if ok else 1), (steps, done)
        if not done.stdout:
            return done.stderr
        reply = json.loads(done.stdout)
        assert reply["ok"] == ok, (steps, reply)
        return reply

    def red():
        return struct.unpack_from("<If", scene.read_bytes(), 16)[1]

    assert "no game is running" in live(code=1)
    log = root / "dev.log"
    with running(pen, project, log):
        # Time stands still between two requests, and steps are exact.
        paused = live("pause")
        assert paused["paused"] and paused["size"] == [480, 320], paused
        assert live()["frame"] == paused["frame"]
        assert live("step=3")["frame"] == paused["frame"] + 3

        # A rewind happens once, also when nothing follows it.
        back = live("step=10", "rewind=4")["frame"]
        assert back == paused["frame"] + 9, back
        time.sleep(.3)
        assert live()["frame"] == back
        live("ask=nothing", ok=False)
        assert "error" in live("ask=import,missing", ok=False)

        # Coordinates use a page 960 wide. Names cannot leave the folder.
        shots = live("shot=whole", "region=96,64,192,128,part", "point=480,320")["captures"]
        assert [c["kind"] for c in shots] == ["shot", "region", "point"], shots
        assert png_size(shots[0]["path"]) == (480, 320)
        assert png_size(shots[1]["path"]) == (96, 64) and shots[1]["at"] == [96, 64, 192, 128]
        assert Path(shots[1]["path"]) == project / ".pen/shots/part.png"
        live("shot=../outside", ok=False)
        assert "unknown script step" in live("sing=1", ok=False)["error"]
        film = live("film=run,2 step=10 cut")["captures"][0]
        assert film["count"] == 5 and len(film["frames"]) == 5, film
        assert png_size(film["path"])[0] > png_size(film["pictures"] % 1)[0]

        (project / ".pen/shots/taken.png").mkdir()
        assert "could not save the film" in live("film=taken", "step=10", "cut", ok=False)["error"]

        # The game writes its scene as text, which edits it from outside.
        live("move=10,10", "step=1", "scene")
        assert json.loads(text.read_text()) == {"red": 51} and red() == 51, text.read_text()
        text.write_text('{"red": 102}')
        live("built")
        assert red() == 102
        live("scene")
        assert json.loads(text.read_text()) == {"red": 102}
        for broken, why in [("", "main.scene.json"), ('{"red": }', "line 1"), ('{"rod": 1}', "rod"), ('{"red": "x"}', "needs a number")]:
            text.write_text(broken)
            build = live("built", ok=False)["build"]
            assert "main.scene.json" in build["message"] and why in build["message"], build
            assert red() == 102
        # A changed description applies to the running session.
        fields = project / "src/assets/scene.json"
        fields.write_text('{"fields":["blue"]}')
        assert "red" in live("built", ok=False)["build"]["message"]
        text.write_text('{"blue": 102}')
        live("built")
        fields.write_text('{"fields":')
        assert "scene.json: " in live("built", ok=False)["build"]["message"]
        fields.write_text('{"fields":["red"]}')
        assert "blue" in live("built", ok=False)["build"]["message"]
        # Saving the scene over a refused file settles it.
        live("scene")
        live("built")
        text.write_text('{"red": 102}')
        live("built")
        assert subprocess.run([pen, "scene", project, "--check"]).returncode == 0
        text.unlink()
        live("scene")
        assert json.loads(text.read_text()) == {"red": 102}
        # The game's own undo covers an edit from outside, and a save in
        # the game writes the text again.
        live("move=20,20", "step=1", "scene")
        assert red() == 51, red()
        live("move=30,30", "step=1")
        assert json.loads(text.read_text()) == {"red": 153} and red() == 153

        # An answer covers the edit made just before the question.
        source.write_bytes(b"?")
        refused = live("built", ok=False)
        assert refused["build"]["message"] and refused["error"], refused
        # The game cannot run this program. New assets do not change that.
        source.write_bytes(counter(root, schema=2))
        assert "state schema changed" in live("built", ok=False)["build"]["message"]
        (project / "src/assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[] }')
        assert "state schema changed" in live("built", ok=False)["build"]["message"]
        editor(root / "guest", [(200, "")])
        source.write_bytes((root / "guest/game.wasm").read_bytes())
        reloaded = live("built", "built")
        assert any("game reloaded" in line for line in reloaded.get("log", [])), (reloaded, log.read_text())

        # A request that waits for the player gives way to the next one.
        waiting = subprocess.Popen([pen, "live", "--project", project, "mark"], stdout=subprocess.PIPE, text=True)
        time.sleep(.5)
        assert "answers" in live("ask=frame")
        assert "another request" in waiting.communicate(timeout=10)[0] and waiting.returncode == 1
        assert subprocess.run([pen, "live", "--project", project, "--timeout", "1", "mark"],
                              capture_output=True).returncode == 1
        live()
        # A request that gave up between a press and its release does not
        # block the ones after it.
        mailbox = project / ".pen/live"
        (mailbox / "1.cancel").write_text("")
        (mailbox / "1.steps").write_text("key=Space")
        time.sleep(.5)
        assert not (mailbox / "1.cancel").exists()
        live()
    # A session that starts with a broken text says so until it is corrected.
    text.write_text("{")
    fields.write_text("{")
    with running(pen, project, log):
        assert "scene.json: json" in live("built", ok=False)["build"]["message"]
        fields.write_text('{"fields":["red"]}')
        assert "line 1" in live("built", ok=False)["build"]["message"]
        live("scene", "built")

    # Text has a length too, but it is not a list of numbers.
    kept = scene.read_bytes()
    fields.write_text('{"fields":[{"count":"values"},{"list":"values"}]}')
    text.write_text('{"values":"abc"}')
    wrong = subprocess.run([pen, "scene", project], capture_output=True, text=True)
    assert wrong.returncode == 1 and "needs a list" in wrong.stderr and scene.read_bytes() == kept, wrong
    fields.unlink()
    text.unlink()

    # A request that gave up leaves no film behind, and one whose frame the
    # game gets wrong stops there.
    source.write_bytes(counter(root, reject_at=500))
    with running(pen, project, log):
        assert subprocess.run([pen, "live", "--project", project, "--timeout", "1", "film=lost", "wait=100000"],
                              capture_output=True).returncode == 1
        assert [c["kind"] for c in live("pause", "shot=kept")["captures"]] == ["shot"]
        broken = live("step=600", "shot=stale", ok=False)
        assert "rejected" in broken["error"] and "captures" not in broken, broken
    assert not (project / ".pen/live/session").exists()
    assert "no game is running" in live(code=1)
    print("[PASS] pen live steers, captures, waits for builds and edits the scene as text")


if __name__ == "__main__":
    import sys
    import tempfile
    with tempfile.TemporaryDirectory() as tmp:
        check_live(sys.argv[1], tmp)
