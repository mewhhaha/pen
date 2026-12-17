"""Scene editing through numeric session packets, without a language plugin."""
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess

from services import frame_header, packet


def editor(game, steps, *, refuse=(), invalid=(), verify=None):
    """Scenes have one lane. Snapshots also contain the step and frame counters."""
    assets = game / "assets"
    assets.mkdir(parents=True, exist_ok=True)
    (game / "game.json").write_text(json.dumps({"name": "editor", "title": "Editor", "players": 1}))
    (assets / "catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    header = frame_header()
    for i in [20, 25, 30, 35, 36, 41, 46, 51, 55, 62, 63, 64, 67, 69, 70, 127, 128, 133, 138, 143,
              198, 200, 205, 206, 207, 208, 209, 210, 214, 221, 222, 223, 225, 226]:
        header[i] = 1
    header[60] = -1
    header[183:193] = [-6, 6, 3, 1, 0.1, 0.9, 0, -10, 6, 0.18]
    header[199], header[216], header[229] = 0.18, 0.5, 16
    header[238:240] = [0.05, 8]
    header[243] = 0.025
    # In a session packet, lane zero appears after the length and op.
    frame = 1024
    flags = {"save": 12, "load": 13, "write": 14, "read": 15, "mark": 16, "undo": 17, "redo": 18}
    tick = []
    for i, (scene, actions) in enumerate(steps, 1):
        tick.append(f"(if (i32.eq (local.get $step) (i32.const {i})) (then")
        if verify and i in verify:
            tick.append(f"(if (f32.ne (local.get $scene) (f32.const {verify[i]})) (then unreachable))")
        if scene is not None:
            tick.append(f"(local.set $scene (f32.const {scene}))")
        for action in actions.split():
            tick.append(f"(f32.store (i32.const {frame+8+4*flags[action]}) (f32.const 1))")
        tick.append("))")
    refusals = [f"""(if (f32.eq (local.get $scene) (f32.const {scene}))
        (then (local.set $scene (f32.const -123)) (local.set $reply (i32.const 192))))"""
                for scene in refuse]
    refusals.extend(f"""(if (f32.eq (local.get $scene) (f32.const {scene}))
        (then (f32.store (i32.const {frame+8+3*4}) (f32.const 10))))""" for scene in invalid)
    source = f"""(module
      (import "pen:guest/1" "exchange" (func $exchange (param i32) (result i32)))
      (memory (export "memory") 2)
      (func (export "pen:allocate") (param i32) (result i32) i32.const 32768)
      (data (i32.const 4) "{packet([4670544, 2, 1, 1])}")
      (data (i32.const 32) "{packet([1])}")
      (data (i32.const 64) "{packet([3, 0, 0, 0])}")
      (data (i32.const 96) "{packet([4])}")
      (data (i32.const 128) "{packet([5, 0])}")
      (data (i32.const 160) "{packet([6])}")
      (data (i32.const 192) "{packet([-1])}")
      (data (i32.const {frame}) "{packet([2, *header])}")
      (func (export "pen:main")
        (local $reply i32) (local $op i32) (local $request i32)
        (local $scene f32) (local $step i32) (local $ticks f32)
        (local.set $reply (i32.const 4))
        (loop $next
          (local.set $request (call $exchange (local.get $reply)))
          (local.set $op (i32.trunc_f32_s (f32.load offset=8 (local.get $request))))
          (if (i32.eqz (local.get $op)) (then return))
          (local.set $reply (i32.const 32))
          (if (i32.eq (local.get $op) (i32.const 2)) (then
            (local.set $ticks (f32.add (local.get $ticks) (f32.const 1)))
            (memory.fill (i32.const {frame+8+12*4}) (i32.const 0) (i32.const 28))
            ;; Tests supply one mouse move per live frame. Startup and
            ;; candidate validation have no such input.
            (if (i32.and (f32.gt (f32.load offset=24 (local.get $request)) (f32.const 0))
                         (f32.ne (f32.load offset=32 (local.get $request)) (f32.const 27))) (then
              (local.set $step (i32.add (local.get $step) (i32.const 1)))
              {" ".join(tick)}))
            (f32.store (i32.const {frame+8+52*4}) (f32.div (local.get $scene) (f32.const 255)))
            (local.set $reply (i32.const {frame}))))
          (if (i32.eq (local.get $op) (i32.const 3)) (then
            (f32.store (i32.const 72) (f32.convert_i32_s (local.get $step)))
            (f32.store (i32.const 76) (local.get $scene))
            (f32.store (i32.const 80) (local.get $ticks))
            (local.set $reply (i32.const 64))))
          (if (i32.eq (local.get $op) (i32.const 4)) (then
            (local.set $step (i32.trunc_f32_s (f32.load offset=12 (local.get $request))))
            (local.set $scene (f32.load offset=16 (local.get $request)))
            (local.set $ticks (f32.load offset=20 (local.get $request)))
            (local.set $reply (i32.const 96))))
          (if (i32.eq (local.get $op) (i32.const 5)) (then
            (f32.store (i32.const 136) (local.get $scene))
            (local.set $reply (i32.const 128))))
          (if (i32.eq (local.get $op) (i32.const 6)) (then
            (local.set $scene (f32.load offset=12 (local.get $request)))
            (local.set $reply (i32.const 160))
            {" ".join(refusals)}))
          br $next)))"""
    subprocess.run(["wat2wasm", "-", "-o", game / "game.wasm"], input=source, text=True, check=True)


STEPS = [
    (11, "mark"), (22, "mark"), (None, "undo"), (None, "redo"),
    (None, "undo"), (66, "mark"), (None, "redo"), (88, ""),
    (None, "undo"), (None, "undo"), (None, "undo"), (None, "redo"),
    (None, "redo"), (None, "write"), (99, "mark"), (None, "read"),
    (None, "save load"), (None, "mark undo"), (None, "save"),
]


def read_slot(path):
    raw = path.read_bytes()
    assert raw[:8] == b"GDEVSAVE"
    version, schema, count = struct.unpack_from("<III", raw, 8)
    assert schema == 1 and version in (1, 2)
    return struct.unpack(f"<{count}f", raw[-count*4:])


def check_save_identity(tmp, pen):
    # Both games use the same schema and are launched from ".". The second
    # step writes a different value so resuming another game's save is visible.
    data = tmp / "game-data"
    env = dict(os.environ, XDG_DATA_HOME=str(data))
    command = [Path(pen).resolve(), "run", "--game", ".", "--headless", "--frames", "1"]

    def launch(game, *args):
        subprocess.run([*command, *args], cwd=game, env=env, check=True, capture_output=True)

    for name, value in (("alpha", 45), ("beta", 46)):
        game = tmp / ("checkout-" + name)
        editor(game, [(value, "save"), (99, "save")])
        runtime = game / ".pen/runtime"
        runtime.mkdir(parents=True)
        (game / "src").mkdir()
        (game / "game.wasm").rename(runtime / "game.wasm")
        (game / "game.json").unlink()
        (game / "assets").rename(game / "src/assets")
        (game / "pen.json").write_text(json.dumps({"game": {"name": name}}))
        launch(game)
        assert read_slot(data / name / "quicksave.bin")[1] == value

    launch(tmp / "checkout-alpha")
    assert read_slot(data / "alpha/quicksave.bin")[1] == 99
    assert read_slot(data / "beta/quicksave.bin")[1] == 46
    assert not (data / "pen/quicksave.bin").exists()
    launch(tmp / "checkout-alpha", "--data", data / "override")
    assert read_slot(data / "override/quicksave.bin")[1] == 45

    bundle = tmp / "exported"
    editor(bundle, [(77, "save")])
    launch(bundle)
    assert read_slot(data / "editor/quicksave.bin")[1] == 77
    print("[PASS] same-schema checkout saves, resume, explicit data and exported identity")


def check_edits(tmp, run, pen):
    tmp = Path(tmp)
    check_save_identity(tmp, pen)
    game = tmp / "editor"
    base = [pen, "run", str(game), "--size", "320x240"]
    # The scene override is both the initial scene and the write target.
    # The player keeps independent quicksaves and leaves data/main.scene alone.
    custom = tmp / "custom bundle"
    editor(custom, [(45, "write"), (89, ""), (None, "read"), (None, "save")], verify={1: 21, 4: 45})
    package = tmp / "packaged editor"
    run([pen, "build", "--no-optimize", "--game", custom, "--out", package])
    art = tmp / "separate assets"
    (custom / "assets").rename(art)
    scene = tmp / "working scene"
    data = custom / "data"
    data.mkdir()
    prefix = b"GDEVSAVE" + struct.pack("<III", 1, 1, 1)
    scene.write_bytes(prefix + struct.pack("<f", 21))
    (data / "main.scene").write_bytes(prefix + struct.pack("<f", 105))
    rec = tmp / "custom.penrec"
    run([pen, "run", custom, "--assets", art, "--scene", scene, "--data", data, "--size", "320x240",
         "--script", "move=10,20 " * 4, "--record-input", rec])
    assert scene.read_bytes() == prefix + struct.pack("<f", 45)
    assert read_slot(data / "main.scene") == (105,)
    assert read_slot(data / "quicksave.bin")[1] == 45
    assert hashlib.sha256(rec.read_bytes()).hexdigest() == (
        "d128e93e077fbead406a831f15b5731f82c753f2822778ffe3ea83becd994426")
    (package / "game/assets").rename(package / art.name)
    (package / scene.name).write_bytes(prefix + struct.pack("<f", 21))
    (package / "saves").mkdir()
    (package / "saves/main.scene").write_bytes((data / "main.scene").read_bytes())
    run(["./play", "--headless", f"--assets={art.name}", "--scene", scene.name, "--data", "saves",
         "--size", "320x240", "--script", "move=10,20 " * 4, "--record-input", "game.penrec"], cwd=package)
    assert (package / scene.name).read_bytes() == scene.read_bytes()
    assert read_slot(package / "saves/main.scene") == (105,)
    assert read_slot(package / "saves/quicksave.bin")[1] == 45
    assert (package / "game.penrec").read_bytes() == rec.read_bytes()
    print("[PASS] external assets, editable scene and independent data in the CLI and packaged player")
    modes = [("vm", [])]
    if Path(pen).with_name("pen-guest").exists():
        modes.append(("native", ["--aot"]))

    def capture(name, count, opts=(), script=None):
        data = tmp / (name + "-data")
        recording = tmp / (name + ".penrec")
        script = script or "move=10,20 " * count
        live = run([*base, *opts, "--data", str(data), "--script", script,
                    "--record-input", str(recording)])
        empty = tmp / (name + "-empty")
        replay = run([*base, *opts, "--data", str(empty), "--replay", str(recording)])
        assert not empty.exists(), empty
        assert next(x for x in live.stdout.split() if x.startswith("fnv1a=")) in replay.stdout
        return live, data, recording

    editor(game, STEPS, verify={4: 11, 5: 22, 8: 66, 10: 11, 12: 0, 14: 66, 17: 66, 19: 99})
    for name, mode in modes:
        result, data, rec = capture("edits-" + name, len(STEPS), mode)
        assert read_slot(data / "quicksave.bin") == (19, 99, 30)
        assert read_slot(data / "main.scene") == (66,)
        assert "nothing to redo" in result.stderr and "nothing to undo" in result.stderr
        # The reference Rust CLI's complete 19-frame record includes both
        # successful file loads, initial edits, preferences and zero-time ticks.
        assert hashlib.sha256(rec.read_bytes()).hexdigest() == (
            "a56f58733d7d12a0c41fde5d9bc2f3f78d865863667f02f56f4589227602a8ea")
        run([pen, "diverge", str(rec), "--game", str(game), "--against", str(game), *mode])
    print("[PASS] 19-frame Rust scene history, branching, load validation, preferences and replay")

    # A guest can mutate itself and refuse a scene, or accept it and return
    # a malformed picture. Neither candidate may replace the active game.
    editor(game, [(33, "write"), (77, "read"), (44, "write"), (88, "read"), (None, "save")],
           refuse=[33], invalid=[44], verify={3: 77, 5: 88})
    for name, mode in modes:
        result, data, rec = capture("invalid-" + name, 5, mode)
        assert result.stderr.count("state replacement rejected") == 2, result
        assert read_slot(data / "quicksave.bin") == (5, 88, 6)
        assert "rejected=0" in result.stdout
    print("[PASS] refused and invalid scene candidates preserve the running guest")

    # The checkpoint at frame 30 has a redo suffix. Undo after a rewind
    # requires that suffix and its original cursor to be restored.
    steps = [(11, "mark"), (22, "mark"), (None, "undo")] + [(None, "")]*27
    steps.extend([(None, "redo"), (None, "undo"), (None, "save")])
    editor(game, steps, verify={31: 11, 32: 22, 33: 11})
    script = "move=10,20 " * 33 + "rewind=2 resume " + "move=10,20 " * 2
    result, data, rec = capture("edits-rewind", 33, script=script)
    assert read_slot(data / "quicksave.bin")[1] == 11
    run([pen, "diverge", str(rec), "--game", str(game)])

    steps = [(i, "mark") for i in range(1, 202)] + [(None, "undo")]*200 + [(None, "save")]
    editor(game, steps, verify={402: 2})
    result, data, rec = capture("bounded-edits", len(steps))
    assert read_slot(data / "quicksave.bin") == (402, 2, 602)
    assert result.stderr.count("nothing to undo") == 1
    print("[PASS] rewind restores the edit cursor and redo suffix, scene history capped at 200")
