"""Cross-check benchmark results, packet section declarations and captured inputs."""
import json
from pathlib import Path
import struct
import subprocess

from mesh import make_frames
from retained import scene
from services import development_steps, fnv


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
    origin = b'{"version":1,"entries":[{"first":52,"end":56,"object":"color"}]}'
    typed = [*empty, 5260632, 3, 0, len(origin), *origin, 22, 6, 2, 1, 0.75, 4, 0, 0.5, 33, 1, 7]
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


def check_packet_errors(pen, tmp):
    game = Path(tmp) / "diagnostics"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":["mesh"],"materials":["material"],"sounds":["sound"]}')
    blank = scene(enabled=False)
    broken = blank.copy()
    broken[52] = float("nan")
    label = {"first": 52, "end": 56, "object": "building:7:42", "system": "lighting",
             "source": {"file": "src/świat.sq", "start": 19, "end": 47}}

    def extension(*entries):
        raw = json.dumps({"version": 1, "entries": entries}, ensure_ascii=False).encode()
        return [0, len(raw), *raw]

    def run(first, second, n):
        make_frames(game, first, second)
        result = subprocess.run([pen, "run", *development_steps(game, 2), "--headless"],
                                check=True, text=True, capture_output=True, timeout=30)
        assert f"frames={2-n} " in result.stdout and f"rejected={n}" in result.stdout, result
        return result.stderr

    # A production player must stop on the first failure. A second
    # diagnostic would prove that the game advanced after that error.
    make_frames(game, broken, [0])
    result = subprocess.run([pen, "run", game, "--headless", "--frames", "2"],
                            text=True, capture_output=True, timeout=30)
    assert result.returncode == 1 and "header.clear.r at frame lane 52" in result.stderr, result
    assert "header.magic" not in result.stderr and "game paused" not in result.stderr, result
    origin = extension(label)
    message = run([*broken, 5260632, 1, *origin], broken, 2)
    assert message.count("header.clear.r at frame lane 52: expected a finite float32, got NaN") == 2, message
    assert message.count("application provenance:") == 1, message
    assert 'object "building:7:42" system "lighting" source "src/świat.sq":19..47 (UTF-8 bytes)' in message
    for invalid in (
        [2, *origin, *origin],
        [1, *extension(label, label)],
        [1, *extension(dict(label, end=len(blank) + 1))],
        [1, *extension(dict(label, unexpected=1))],
        [1, *extension(dict(label, system="é" * 129))],
        [1, *extension(dict(label, source={"file": "src", "start": 3, "end": 1}))],
        [1, 0, 0],
    ):
        message = run([*broken, 5260632, *invalid], [*blank, 5260632, *invalid], 2)
        assert "application provenance:" not in message and ".provenance at frame lane " in message, message
    # The first fault belongs to the inset, even though its child draw is
    # stored later. The second refers to a missing vector element.
    nested = [*blank, *([0] * 48), *([0] * 24)]
    nested[9:11] = [1, 1]
    nested[266 + 45] = 1
    nested[266 + 48 + 2 + 4] = float("-inf")
    truncated = [*blank, 0, 0, 1, 0, 0]
    truncated[3] = 1
    message = run(nested, truncated, 2)
    assert "insets[0].draws[0].transform[4] at frame lane 320: expected a finite float32, got -inf" in message
    assert "draws[0].transform[3] at frame lane 271: expected a finite float32, got missing" in message
    print("[PASS] structural frame diagnostics and bounded packet-local source attribution")

    # Disabled effects still carry settings that must be valid. A bad
    # frame must not prevent the next frame from using a valid boundary.
    for index, bad, good, reason in [
        (52, -0.01, 1, "clear color"),
        (65, 0.26, -0.25, "aberration"),
        (188, 0.1, 1, "exposure percentiles"),
        (205, 0, 0.1, "gamma"),
        (229, 0, 1, "fog needs a positive height"),
        (255, 2.01, 2, "grade sharpness"),
    ]:
        invalid, valid = blank.copy(), blank.copy()
        invalid[index], valid[index] = bad, good
        assert reason in run(invalid, valid, 1)
    print("[PASS] renderer setting limits, disabled effects and valid next frame")
