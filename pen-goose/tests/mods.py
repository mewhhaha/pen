"""Verify isolated mods, capability checks and live-only event ordering."""

import json
import subprocess
from pathlib import Path

from services import packet, recorded_events


def make_mod(root, name, caps, code, tag=9, body=""):
    directory = root / name
    directory.mkdir(exist_ok=True)
    (directory / "mod.json").write_text(json.dumps({"name": name, "capabilities": caps}))
    wat = directory / "mod.wat"
    wat.write_text(f"""(module
      (memory (export "squid:memory") 1)
      (data (i32.const 16) "{packet([1, 1, tag, code, 0, 0, 0])}")
      (global $n (mut i32) (i32.const 0))
      (func (export "squid:allocate") (param i32) (result i32) i32.const 1024)
      (func (export "squid:reset") (param i32) (result i32) i32.const 0)
      (func (export "frame") (param $ptr i32) (result i32)
        {body}
        i32.const 36 local.get $ptr f32.load offset=24 f32.store
        i32.const 40 local.get $ptr f32.load offset=8 f32.store
        i32.const 44 global.get $n f32.convert_i32_u f32.store
        global.get $n i32.const 1 i32.add global.set $n
        i32.const 16))""")
    wasm = directory / "mod.wasm"
    subprocess.run(["wat2wasm", wat, "-o", wasm], check=True)
    abi = b"\x09squid:abi\x02\x01\x05frame\x06\x06\x00"
    with wasm.open("ab") as out:
        out.write(bytes([0, len(abi)]) + abi)
    return directory


def chain(root):
    return [
        make_mod(root, "first", ["input", "observe"], 111),
        make_mod(root, "denied", ["observe"], 222),
        make_mod(root, "blind", ["input"], 333),
        make_mod(root, "reserved", ["input"], 444, tag=13),
        make_mod(root, "trap", ["input"], 555, body="unreachable"),
        make_mod(root, "last", ["observe", "input", "observe"], 666),
    ]


def check_mods(tmp, pen, game, run):
    root = Path(tmp) / "game mods"
    root.mkdir()
    dirs = chain(root)
    rec = root / "live.penrec"
    opts = [pen, "run", "--game", str(game), "--headless"]
    mods = [s for directory in dirs for s in ["--mod", str(directory)]]
    live = run([*opts, *mods, "--script", "key=ArrowRight wait=5", "--frames", "8", "--record-input", str(rec)])
    for name in ("denied", "trap", "reserved"):
        assert live.stderr.count(f"mod {name} stopped:") == 1, live.stderr
    frames = list(recorded_events(rec))
    assert len(frames) == 8
    for i, events in enumerate(frames):
        before = len(events) - 3
        assert events[-3:] == [
            (9, 111, before, i, i),
            (9, 333, 0, i, i),
            (9, 666, before, i, i),
        ], events
    replayed = run([*opts, *mods, "--replay", str(rec)])
    assert "stopped" not in replayed.stderr, replayed.stderr
    assert live.stdout.split("fnv1a=")[1].split()[0] in replayed.stdout
    bad = make_mod(root, "bad", ["unsupported"], 777)
    error = run([*opts, "--mod", str(dirs[0]), "--mod", str(bad), "--frames", "1"], check=False)
    assert error.returncode and "unknown mod capability" in error.stderr
    # This loop never leaves the interpreter's scalar path. Its deadline
    # and word-access traps must still isolate the failure to one mod.
    faults = {
        "slow": ("(loop $again i32.const 1 br_if $again)", "deadline"),
        "load": ("i32.const -1 i32.load offset=1 drop", "i32.load out of bounds"),
        "store": ("i32.const 65533 f32.const 1 f32.store", "f32.store out of bounds"),
    }
    failing = []
    for name, (body, _) in faults.items():
        failing.extend(["--mod", str(make_mod(root, name, ["input"], 888, body=body))])
    continued = run(
        [*opts, *failing, "--mod", str(dirs[0]), "--frames", "2", "--record-input", str(rec)]
    )
    for name, (_, reason) in faults.items():
        assert continued.stderr.count(f"mod {name} stopped:") == 1 and reason in continued.stderr, continued.stderr
    assert [events[-1][1] for events in recorded_events(rec)] == [111, 111]
    print("[PASS] simultaneous mods, permissions, failure isolation and replay")
