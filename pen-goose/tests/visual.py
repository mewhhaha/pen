"""Visual tests use the named checkout format and real rendered screenshots."""
import json
from pathlib import Path
import subprocess

from images import png, shot_pixels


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
