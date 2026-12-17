"""Visual tests use the named checkout format and real rendered screenshots."""
from contextlib import closing
import http.client
import json
import re
import select
import time
from pathlib import Path
import subprocess

from images import png, shot_pixels


def check_visual_history(pen, tmp):
    # The same sequence of jittered pictures should reach the GPU whether
    # a single scenario sends them or each comes from a new guest.
    from mesh import make_frames, motion_fixture
    from services import frame_header

    game = tmp / "visual-temporal"
    picture, _ = motion_fixture(game, "temporal", 1)

    def capture(name, cases, second):
        make_frames(game, picture, second, startup=picture)
        data = {"size": [320, 240], "scenarios": {k: {"script": v} for k, v in cases.items()}}
        manifest = game / "suite.json"
        manifest.write_text(json.dumps(data))
        out = game / name
        subprocess.run(
            [pen, "test", manifest, "--game", game, "--out", out, "--golden", game / "saved", "--update"],
            check=True, capture_output=True, timeout=90,
        )
        shots = json.loads((out / "review.json").read_text())["shots"]
        return [shot_pixels(out / s["scenario"] / s["file"]) for s in shots]

    continuous = capture("continuous", {"all": "shot=a shot=b shot=c"}, picture)
    # A guest accidentally reused across cases would send an empty frame.
    separate = capture("separate", {key: f"shot={key}" for key in "abc"}, frame_header())
    assert len(continuous) == 3 and continuous[0] != continuous[1]
    assert separate == continuous
    print("[PASS] visual scenarios retain temporal history across independent guests")


def check_visual(pen, game, tmp):
    work = Path(tmp) / "visual"
    work.mkdir()
    out = work / "run"
    golden = work / "saved"
    source = work / "scenarios.json"
    cases = {
        "size": [320, 240],
        "fps": 30,
        "threshold": 0.001,
        "scenarios": {
            "move right": {
                "about": 'Hold <right> & "jump"',
                "script": ["shot=first", "down=ArrowRight wait=20 up=ArrowRight", "shot=last"],
            },
            "idle": {"script": "shot=first"},
        },
    }

    def invoke(*args, ok=True):
        source.write_text(json.dumps(cases))
        result = subprocess.run(
            [pen, "test", source, "--game", game, "--out", out, "--golden", golden, *args],
            text=True, capture_output=True, timeout=90,
        )
        assert (result.returncode == 0) == ok, (args, result.stderr)
        return result.stderr

    def shots():
        return json.loads((out / "review.json").read_text())["shots"]

    assert "3 written" in invoke("--update")
    assert [s["status"] for s in shots()] == ["Updated"] * 3
    a = golden / "idle" / "first.png"
    b = golden / "move right" / "first.png"
    c = golden / "move right" / "last.png"
    assert shot_pixels(a) == shot_pixels(b) != shot_pixels(c)
    page = (out / "review.html").read_text()
    assert "Hold &lt;right&gt; &amp; &quot;jump&quot;" in page
    assert 'href="move%20right/last.golden.png"' in page
    assert "3 passed, 0 failed" in invoke("--only", "dle", "--only", "right")
    assert [(s["scenario"], s["file"]) for s in shots()] == [
        ("idle", "first.png"), ("move right", "first.png"), ("move right", "last.png"),
    ]
    assert all(s["status"] == "Passed" and "RMSE 0.0000%" in s["summary"] for s in shots())

    a.unlink()
    b.write_bytes(png(1, 1, 8, 6, b"\0\0\0\0\xff"))
    c.write_bytes(png(320, 240, 8, 6, (b"\0" + b"\xff\0\xff\xff" * 320) * 240))
    assert "3 failed" in invoke(ok=False)
    assert [s["status"] for s in shots()] == ["Missing", "Resized", "Failed"]
    diff = out / "move right" / "last.diff.png"
    assert max(shot_pixels(diff)[::4]) == 255
    assert "--review" in invoke("--last", ok=False)
    if Path(pen).with_name("pen-socket").is_file():
        source.unlink()
        (out / "review.html").unlink()
        # Neither the scenario source nor a working game is needed for --last.
        command = [pen, "test", source, "--out", out, "--golden", golden, "--review", "--port", "0"]
        check_review([*command, "--game", work / "absent", "--last"], out, golden)
        source.write_text(json.dumps(cases))
        check_review([*command, "--game", game], out, golden, live=True)
    assert "2 written" in invoke("--only", "right", "--update")
    assert not a.exists() and not diff.exists()
    assert "no visual scenario matches" in invoke("--only", "unknown", ok=False)
    cases["software_threshold"] = 2
    assert "within 0..1" in invoke(ok=False)
    del cases["software_threshold"]
    cases["scenarios"] = {"idle": {"script": "wait=3"}}
    assert "took no shots" in invoke(ok=False) and shots() == []
    cases["scenarios"] = {"../escape": {"script": "shot=unexpected"}}
    assert "invalid scenario" in invoke("--update", ok=False)
    assert not (work / "escape").exists()
    print("[PASS] named visual scenarios, multiple shots, filtering, comparison and offline review")


def check_review(command, out, golden, *, live=False):
    server = subprocess.Popen(command, stderr=subprocess.PIPE)
    try:
        log = b""
        end = time.monotonic() + 90
        while not (address := re.search(rb"http://127\.0\.0\.1:(\d+)/", log)):
            assert select.select([server.stderr], [], [], max(0, end-time.monotonic()))[0], log
            chunk = server.stderr.read1(4096)
            assert chunk, log
            log += chunk
        port = int(address[1])

        def request(path, status, data=None, **headers):
            with closing(http.client.HTTPConnection("127.0.0.1", port, timeout=10)) as conn:
                body = None if data is None else json.dumps({"shots": data})
                conn.request("GET" if body is None else "POST", path, body, headers)
                result = conn.getresponse()
                content = result.read()
                assert result.status == status, (result.status, path, content[:100])
                return content

        assert b"Golden images" in request("/", 200)
        actual = (out / "move right/last.png").read_bytes()
        assert request("/move%20right/last.png?shot=2", 200) == actual
        request("/review.json", 404)
        request("/", 403, Host="other.example")
        request("/accept", 405)
        accept = ["move right/last.png"]
        headers = {"Content-Type": "application/json; charset=utf-8"}
        request("/accept", 403, accept)
        request("/accept", 403, accept, Origin="http://other.example", **headers)
        request("/accept", 400, [*accept, "idle/missing.png"], **headers)
        dest = golden / accept[0]
        if live:
            assert dest.read_bytes() == actual and b"2 failed" in log
        else:
            assert dest.read_bytes() != actual
            assert b"accepted move right" in request(
                "/accept", 200, accept, Origin=f"http://127.0.0.1:{port}", **headers)
            assert dest.read_bytes() == actual == (out / "move right/last.golden.png").read_bytes()
        assert not (golden / "idle/first.png").exists()
    finally:
        server.terminate()
        server.wait(timeout=5)
        server.stderr.close()
    print("[PASS] loopback review of", "new run" if live else "saved results and selected golden update")
