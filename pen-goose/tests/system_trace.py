"""Run a traced ABI 8 game through Pen's normal session boundary."""

import json
import os
import subprocess
from pathlib import Path

from mesh import scene_packet
from remote_tools import paused_game
from services import frame_header, packet


def trace_guest(game, *, fault="", systems=1):
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    frame = scene_packet(lambda *_: frame_header(), 1)
    for i in [20, 25, 30, 35, 46, 51, 67, 69, 198, 200, *range(205, 211)]:
        frame[i] = 1
    frame[36] = frame[41] = 0.25
    # Trace the frame in a separate exported entry. Empty replies are
    # mandatory and the main exchange may not see the marker packets.
    source = f"""(module
      (import "squid:host/1" "call_array_f32_array_f32"
        (func $exchange (param externref i32) (result i32)))
      (memory (export "squid:memory") 2)
      (global $trace (mut i32) (i32.const 0))
      (func $alloc (export "squid:allocation") (param i32) (result i32) i32.const 32768)
      (func (export "squid:allocate") (param i32) (result i32) (call $alloc (local.get 0)))
      (func (export "squid:reset") (param i32) (result i32) i32.const 0)
      (func (export "squid:finish_invocation") (result i32) i32.const 0)
      (data (i32.const 4) "{packet([4670544, 2, 1, 0])}")
      (data (i32.const 32) "{packet([1])}")
      (data (i32.const 64) "{packet([3, 5])}")
      (data (i32.const 96) "{packet([4])}")
      (data (i32.const 512) "{packet([2, *frame])}")
      (data (i32.const 2048) "{packet([-4670544, 1, 4, 8, *map(ord, "Étape")])}")
      (data (i32.const 2200) "{packet([-4670544, 0, 4, 8])}")
      (data (i32.const 2300) "{packet([-4670544, 1, 3, 9])}")
      (data (i32.const 2400) "{packet([-4670544, 0, 3, 9])}")
      (func $marker (param externref i32)
        (if (i32.load (call $exchange (local.get 0) (local.get 1))) (then unreachable)))
      (func (export "main_trace") (param externref) (result i32)
        (global.set $trace (i32.const 1))
        (call $main (local.get 0)))
      (func $main (export "main") (param $host externref) (result i32)
        (local $reply i32) (local $op f32) (local $i i32)
        (local.set $reply (i32.const 4))
        (loop $next
          (local.set $op (f32.load offset=8 (call $exchange (local.get $host) (local.get $reply))))
          (if (f32.eq (local.get $op) (f32.const 0)) (then (return (i32.const 0))))
          (local.set $reply (i32.const 32))
          (if (f32.eq (local.get $op) (f32.const 2)) (then
            (if (global.get $trace) (then
              (call $marker (local.get $host) (i32.const 2048))
              (local.set $i (i32.const {systems}))
              (loop $inner
                (f32.store (i32.const 2316) (f32.convert_i32_u (local.get $i)))
                (f32.store (i32.const 2416) (f32.convert_i32_u (local.get $i)))
                (call $marker (local.get $host) (i32.const 2300))
                (drop (call $alloc (i32.const 0)))
                (drop (call $alloc (i32.const 80)))
                {fault}
                (call $marker (local.get $host) (i32.const 2400))
                (br_if $inner (local.tee $i (i32.sub (local.get $i) (i32.const 1)))))
              (call $marker (local.get $host) (i32.const 2200))))
            (local.set $reply (i32.const 512))))
          (if (f32.eq (local.get $op) (f32.const 3)) (then (local.set $reply (i32.const 64))))
          (if (f32.eq (local.get $op) (f32.const 4)) (then (local.set $reply (i32.const 96))))
          br $next)
        unreachable))"""
    wasm = game / "game.wasm"
    subprocess.run(["wat2wasm", "-", "-o", wasm], input=source, text=True, check=True)
    abi = b"\x09squid:abi\x08\2\4main\4\6\6\0\x0amain_trace\4\6\6\0\0"
    with wasm.open("ab") as out:
        out.write(bytes([0, len(abi)]) + abi + b"\0\x12\x10squid:invocation\x01")


def check_systems(pen, scratch, *mode):
    game = Path(scratch) / ("trace-systems" + "".join(mode))
    trace_guest(game)
    target = game / "events.json"
    summary = game / "events.summary.json"
    cmd = [pen, "run", "--game", game, "--headless", "--size", "320x240", "--frames", "3", *mode]
    env = dict(os.environ, PEN_TRACE_SYSTEMS=str(target), PEN_TRACE_LIMIT="8")
    proc = subprocess.run(cmd, check=False, env=env, text=True, capture_output=True, timeout=20)
    assert proc.returncode == 0, proc
    data = json.loads(target.read_text())
    counts = json.loads(summary.read_text())
    assert data["droppedEvents"] == counts["dropped_events"] == 5
    assert len(data["traceEvents"]) == 8
    for event in data["traceEvents"]:
        assert event["ph"] == "X" and event["dur"] >= 0 and not event["args"]["aborted"]
    assert [
        (row["stage"], row["name"], row["calls"], row["allocated_bytes"], row["allocations"])
        for row in counts["systems"]
    ] == [
        ("Event", "system 1", 4, 320, 4),
        ("Guest", "Create", 1, 0, 0),
        ("Guest", "Frame", 4, 384, 20),
        ("Update", "Étape", 4, 352, 12),
    ]
    # One capture must include the newly restored instance and preserve
    # earlier rows. Only the explicit save needs a snapshot in this script.
    save = game / "state.save"
    script = f"wait=2 save={save} wait=1 load={save} wait=4"
    restore = cmd.copy()
    restore[restore.index("--frames") + 1] = "12"
    subprocess.run(
        [*restore, "--script", script],
        check=True,
        env=dict(env, PEN_TRACE_LIMIT="100"),
        text=True,
        capture_output=True,
        timeout=20,
    )
    rows = json.loads(summary.read_text())["systems"]
    assert {row["name"]: row["calls"] for row in rows} == {
        "Create": 1,
        "Frame": 14,
        "Restore": 1,
        "Snapshot": 1,
        "system 1": 14,
        "Étape": 14,
    }, rows
    data = json.loads(target.read_text())["traceEvents"]
    frames = [(event["tid"], event["args"]["frame"]) for event in data if event["name"] == "Frame"]
    assert frames == [(1, i) for i in range(1, 7)] + [(2, i) for i in range(1, 9)], frames
    assert next(row for row in rows if row["name"] == "Étape")["allocated_bytes"] == 14 * 88
    bad = Path(scratch) / ("trace-mismatch" + "".join(mode))
    trace_guest(bad, fault="(call $marker (local.get $host) (i32.const 2200))")
    cmd[3] = bad
    proc = subprocess.run(cmd, check=False, env=env, text=True, capture_output=True, timeout=20)
    assert proc.returncode and "mismatched system trace" in proc.stderr, proc
    aborted = [e["name"] for e in json.loads(target.read_text())["traceEvents"] if e["args"]["aborted"]]
    assert aborted == ["system 1", "Étape", "Frame"], aborted
    # A direct trap after an allocation has no final exchange callback.
    trap = Path(scratch) / ("trace-trap" + "".join(mode))
    trace_guest(trap, fault="unreachable")
    cmd[3] = trap
    proc = subprocess.run(cmd, check=False, env=env, text=True, capture_output=True, timeout=20)
    assert proc.returncode, proc
    rows = json.loads(summary.read_text())["systems"]
    assert {row["name"]: (row["allocated_bytes"], row["allocations"]) for row in rows if row["aborted"]} == {
        "system 1": (80, 1),
        "Étape": (84, 2),
        "Frame": (88, 3),
    }, rows
    print("[PASS] nested guest system trace, event cap, allocation totals, restore and aborted spans", *mode)


def read_systems(answer):
    header, data = answer.split(":")
    assert header == "ok 66", header
    lanes = iter(map(float, data.split()))
    rows = []
    for stage in lanes:
        ident, calls, mean, peak, parallel, size, allocations, n = [next(lanes) for _ in range(8)]
        assert parallel == 0 and (0 <= mean <= peak if calls else mean == peak == -1)
        name = "".join(chr(int(next(lanes))) for _ in range(int(n)))
        rows.append((stage, ident, name, calls, size, allocations))
    return rows


def check_system_pages(pen, scratch, *mode):
    from unittest.mock import patch

    game = Path(scratch) / ("trace-pages" + "".join(mode))
    trace_guest(game, systems=65)
    with (
        patch.dict(os.environ, PEN_TRACE_SYSTEMS=str(game / "events.json"), PEN_TRACE_LIMIT="5"),
        paused_game(pen, game, *mode) as query,
    ):
        assert query("systems", 2, fail=True) == "failed"
        first = read_systems(query("systems", 1))
        assert len(first) == 64 and all(row[3] == 0 for row in first)
        assert query("step") == "ok 0"
        later = read_systems(query("systems", 1, 64))
        assert later == [(3, 65, "system 65", 0, -1, -1), (4, 8, "Étape", 0, -1, -1)]
        rows = read_systems(query("systems", 1)) + read_systems(query("systems", 1, 64))
        assert rows[:-1] == [(3, i, f"system {i}", 1, 80, 1) for i in range(1, 66)], rows[:2]
        assert rows[-1] == (4, 8, "Étape", 1, 65 * 88, 65 * 3), rows[-1]
        assert read_systems(query("systems", 1)) == first
        assert query("systems", 0) == "ok 0"
    print("[PASS] live system timing, allocation counts, frozen pagination and reset", *mode)
