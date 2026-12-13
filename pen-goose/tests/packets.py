"""Cross-check benchmark results, packet section declarations and captured inputs."""
import json
from pathlib import Path
import struct
import subprocess

from mesh import make_frames
from retained import scene
from services import fnv


def check_packets_and_bench(pen, bundle, tmp):
    def invoke(*args, ok=True):
        result = subprocess.run([pen, *args], text=True, capture_output=True, timeout=30)
        assert (result.returncode == 0) == ok, result
        return result

    base = Path(tmp) / "base.json"
    fast = Path(tmp) / "fast.json"
    args = ["bench", bundle, "--frames", "151", "--runs", "2", "--json"]
    result = json.loads(invoke(*args, "--script", "down=ArrowRight wait=60 up=ArrowRight").stdout)
    assert result["format"] == 1 and result["game"] == f"{fnv((Path(bundle) / 'game.wasm').read_bytes()):016x}"
    assert (result["frames"], result["warmup"], result["runs"]) == (151, 120, 2)
    assert set(result["metrics"]) == {
        "guest_mean_ms", "guest_median_ms", "guest_p95_ms", "snapshot_median_ms", "load_ms",
    }
    assert all(v >= 0 for v in result["metrics"].values())
    # Millisecond differences on a CI host vary. Compare only the cost of
    # loading the Rust example, against deliberately separated bounds.
    base.write_text(json.dumps({**result, "game": "another", "metrics": {"load_ms": 1e6}, "frames": 300}))
    check = invoke(*args, "--compare", base)
    assert "another game.wasm" in check.stderr and "warm-up" in check.stderr
    assert json.loads(check.stdout)["game"] == result["game"]
    fast.write_text(json.dumps({**result, "metrics": {"load_ms": 1e-8}}))
    failed = invoke(*args, "--compare", base, "--compare", fast, ok=False)
    assert "REGRESSED" in failed.stderr and "load_ms" in failed.stderr
    assert json.loads(failed.stdout)["runs"] == 2
    invoke(*args, "--compare", fast, "--threshold", "1e20")
    fast.write_text(json.dumps({**result, "format": 99}))
    assert "format 99" in invoke(*args, "--compare", fast, ok=False).stderr
    for extra in (["--frames", "120"], ["--runs", "0"], ["--threshold", "10"], ["--script", "bad=step"]):
        invoke(*args, *extra, ok=False)
    print("[PASS] benchmark JSON, warm-up, scripts, best of multiple baselines and regression thresholds")

    game = Path(tmp) / "declarations"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    (game / "pen.json").write_text(json.dumps({"protocol": {
        "events": {"Jump": {"tag": 12, "fields": {"height": "f32", "held": "flag"}}},
        "sections": {"Progress": {"tag": 22, "fields": {"level": "integer", "done": "flag", "ratio": "f32"}}},
    }}))
    # Provenance is private. Unknown tags and invalid typed payloads are
    # still observable as their original numeric lanes.
    empty = scene(enabled=False)
    typed = [*empty, 5260632, 3, 0, 0, 22, 6, 2, 1, 0.75, 4, 0, 0.5, 33, 1, 7]
    untyped = [*empty, 5260632, 1, 22, 3, 1.5, 1, 0]
    make_frames(game, typed, untyped)
    target = game / "pairs"
    packets = ["packets", target, "--game", game]
    invoke(*packets, "--script", "game=jump,1.25,1 game=12,1.25,1 wait=1")
    for frame in range(2):
        data = (target / "input" / f"{frame:05}.f32").read_bytes()
        assert struct.unpack_from("<5f", data, len(data)-20) == (100, 12, 1.25, 1, 0)
    sections = target / "extensions.jsonl"
    assert [json.loads(row) for row in sections.read_text().splitlines()] == [
        {"frame": 1, "sections": [
            {"section": "Progress", "records": [
                {"level": 2, "done": True, "ratio": 0.75}, {"level": 4, "done": False, "ratio": 0.5},
            ]},
            {"tag": 33, "values": [7]},
        ]},
        {"frame": 2, "sections": [{"tag": 22, "values": [1.5, 1, 0]}]},
    ]
    for token in ("Jump,1,2", "Jump,0", "Other", "11,1,2,3,4", "11,inf", "11,x"):
        invoke(*packets, "--script", "game=" + token, ok=False)
    note = target / "input/notes.f32"
    note.write_text("keep")
    invoke(*packets, "--frames", "1")
    assert not sections.exists() and note.read_text() == "keep"
    assert sorted(p.name for p in (target / "input").iterdir()) == ["00000.f32", "notes.f32"]
    assert [p.name for p in (target / "output").iterdir()] == ["00000.f32"]
    print("[PASS] named events, typed and raw game sections, and shorter recapture")
