"""A guest asks for declared migrations, then snapshots the exact restore input."""
import json
from pathlib import Path
import struct
import subprocess

from services import frame_header, packet


def state_file(sections):
    state = [5678, 1, len(sections)]
    for key, version, width, values in sections:
        state.extend([key, version, width, len(values), *values])
    return struct.pack(f"<8sIII{len(state)}f", b"GDEVSAVE", 1, 1, len(state), *state)


def restoring_guest(game, clear=0):
    def answer(old):
        report = [4, 5680, 5]
        for i in range(5):
            if i == 4:
                report.extend([104, 1, 1, 2])  # Already migrated in the guest.
            else:
                report.extend([100+i, 2 if old else 0, 1 if old else 2, 2])
        return packet(report)

    # A migration retry must use a fresh guest. A validation frame between
    # restores is different. Replay discards it with an explicit restore
    # on the same guest. Snapshot is an owned copy
    # of the last restore payload, so we can inspect it after further calls.
    frame = [2, *frame_header()]
    frame[1+52] = clear
    source = f"""(module
      (import "pen:guest/1" "exchange" (func $exchange (param i32) (result i32)))
      (memory (export "memory") 2)
      (func (export "pen:allocate") (param i32) (result i32) i32.const 32768)
      (data (i32.const 4) "{packet([4670544, 2, 1, 0])}")
      (data (i32.const 32) "{packet([1])}")
      (data (i32.const 64) "{answer(True)}")
      (data (i32.const 192) "{answer(False)}")
      (data (i32.const 512) "{packet(frame)}")
      (data (i32.const 4096) "{packet([3])}")
      (func (export "pen:main")
        (local $reply i32) (local $op f32) (local $seen i32) (local $request i32)
        (local.set $reply (i32.const 4))
        (loop $next
          (local.set $request (call $exchange (local.get $reply)))
          (local.set $op (f32.load offset=8 (local.get $request)))
          (if (f32.eq (local.get $op) (f32.const 0)) (then return))
          (local.set $reply (i32.const 32))
          (if (f32.eq (local.get $op) (f32.const 2)) (then
            (local.set $seen (i32.const 0))
            (local.set $reply (i32.const 512))))
          (if (f32.eq (local.get $op) (f32.const 3)) (then
            (local.set $reply (i32.const 4096))))
          (if (f32.eq (local.get $op) (f32.const 4)) (then
            (if (local.get $seen) (then unreachable))
            (local.set $seen (i32.const 1))
            (i32.store (i32.const 4096) (i32.sub (i32.load (local.get $request)) (i32.const 1)))
            (memory.copy (i32.const 4104) (i32.add (local.get $request) (i32.const 12))
              (i32.mul (i32.sub (i32.load (local.get $request)) (i32.const 2)) (i32.const 4)))
            (local.set $reply (select (i32.const 64) (i32.const 192)
              (f32.eq (f32.load offset=28 (local.get $request)) (f32.const 1))))))
          br $next)))"""
    subprocess.run(["wat2wasm", "-", "-o", game / "game.wasm"], input=source, text=True, check=True)


def check_adapter(tmp, run, pen):
    game = Path(tmp) / "persist"
    assets = game / "assets"
    assets.mkdir(parents=True)
    (game / "game.json").write_text('{"name":"persist","title":"Persistence"}')
    (assets / "catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    restoring_guest(game)
    settings = assets / "saved.json"
    data = game / "data"
    data.mkdir()
    save = data / "quicksave.bin"
    shot = game / "snapshot.bin"
    rec = game / "previous.penrec"
    old = [
        (100, 1, 0, [8, 9]),
        (101, 1, 0, [2, 6, 7, 4, 5]),
        (102, 1, 2, [1, 3, 4, 0, 19, 20]),
        (103, 1, 2, [1, 7, 8, 1, 4, 5]),
        (104, 1, 0, [6, 5]),
        (300, 9, 0, [-0.0]),
    ]
    expected = state_file([
        (100, 2, 0, [1, 2, 8, 9, 3]),
        (101, 2, 0, [5, 1, 2, 6, 7, 3, 1, 2, 4, 5, 3]),
        (102, 2, 5, [1, 1, 2, 3, 4, 3, 0, 0, 0, 0, 0, 0]),
        (103, 2, 5, [1, 1, 2, 7, 8, 3, 1, 1, 2, 4, 5, 3]),
        *old[4:],
    ])
    original = state_file(old)
    save.write_bytes(original)
    base = [pen, "run", str(game), "--data", str(data)]
    command = [*base, "--script", f"wait=1 save={shot}"]
    run([*command, "--record-input", str(rec)])
    assert shot.read_bytes() == original
    settings.write_text('{"format":"opaque"}')
    run(command)
    assert shot.read_bytes() == original
    kinds = ["resource", "snapshotted resource", "component", "snapshotted component", "resource"]
    declaration = {"format": "ink-persist-v1", "types": {
        f"item{i}": {"key": 100+i, "kind": kind, "versions": {
            "2": [{"name": "new", "type": "vec2", "default": [1, 2]},
                  {"name": "renamed", "was": "old", "lanes": 2},
                  {"name": "count", "type": "u32", "default": 3}],
            "1": [{"name": "old", "type": "vec2"}]}}
        for i, kind in enumerate(kinds)}}
    settings.write_text(json.dumps(declaration))
    result = run(command)
    assert shot.read_bytes() == expected, result
    assert "migrated section 100 from version 1 to 2 as saved.json declares" in result.stderr
    assert "migrated section 104 from version 1 to 2 as saved.json" not in result.stderr
    assert save.read_bytes() == original
    if Path(pen).with_name("pen-guest").exists():
        run([*command, "--aot"])
        assert shot.read_bytes() == expected
    # An old recording restores through the same adapter even if the player
    # no longer has the save. A script load should work mid-session too.
    save.unlink()
    result = run([*base, "--replay", str(rec)])
    assert "migrated section 100" in result.stderr
    # Same Wasm and visible frame, different persisted state. Divergence
    # comparisons need each bundle's own declaration and post-frame state.
    reference = game / "reference"
    (reference / "assets").mkdir(parents=True)
    for name in ("game.wasm", "game.json", "assets/catalog.json"):
        (reference / name).write_bytes((game / name).read_bytes())
    (reference / "assets/saved.json").write_text('{"format":"ink-persist-v1"}')
    diverge = [pen, "diverge", str(rec), "--game", str(game), "--against", str(reference)]
    result = run(diverge, check=False)
    assert result.returncode and "frame 0" in result.stderr, result
    assert "packet is the same" in result.stderr and "section 100: version 1" in result.stderr, result
    (reference / "assets/saved.json").write_bytes(settings.read_bytes())
    assert "IDENTICAL" in run(diverge).stdout
    changed = json.loads(settings.read_text())
    changed["types"]["item2"]["versions"]["2"][0]["default"][0] = 7
    (reference / "assets/saved.json").write_text(json.dumps(changed))
    result = run(diverge, check=False)
    assert result.returncode and "entity 0 lane 0: 7 -> 1" in result.stderr, result
    (reference / "assets/saved.json").write_bytes(settings.read_bytes())
    restoring_guest(reference, clear=0.25)
    result = run(diverge, check=False)
    assert result.returncode and "clear[0] (lane 52)" in result.stderr, result
    assert "state after it is the same" in result.stderr, result
    shot.write_bytes(original)
    run([*base, "--script", f"load={shot} wait=1 save={shot}"])
    assert shot.read_bytes() == expected
    # Reject an invalid declaration before starting a guest, including a
    # startup without a quicksave. The same check applies in the checkout.
    project = game / "checkout"
    compiled = project / "src/assets"
    compiled.mkdir(parents=True)
    (compiled / "catalog.json").write_bytes((assets / "catalog.json").read_bytes())
    (project / "pen.json").write_text('{"game":{"name":"check","title":"Check","players":1}}')
    check = [pen, "check", "--project", str(project)]
    config = compiled / "saved.json"
    config.write_text(settings.read_text())
    assert "state adapter checked" in run(check).stderr
    invalid = json.loads(settings.read_text())
    invalid["types"]["item0"]["versions"]["1"][0]["type"] = "vec3"
    for bad, reason in [
        ({}, "explicit format"), ({"format": "other"}, "unsupported state format"),
        ({"format": "opaque", "types": {}}, "opaque state cannot declare"),
        (invalid, "takes 2 lanes in version 2 and 3 in 1"),
        (dict(declaration, types={"a": declaration["types"]["item0"],
                                  "b": declaration["types"]["item0"]}), "two saved types have key"),
    ]:
        settings.write_text(json.dumps(bad))
        config.write_text(settings.read_text())
        for args in (check, command):
            failed = run(args, check=False)
            assert failed.returncode and reason in failed.stderr, failed
        run([*check, "--assets-only"])
    settings.write_text(json.dumps(declaration))
    save.write_bytes(state_file([(100, 1, 0, [6])]))
    rejected = run(command, check=False)
    assert rejected.returncode and "invalid resource width" in rejected.stderr, rejected
    print("[PASS] explicit state adapters, guest-first saves, fresh migration, replay and script load")
