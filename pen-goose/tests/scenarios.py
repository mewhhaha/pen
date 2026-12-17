"""Drive a pen:guest/1 game with independent ABI 8 callback exports."""
import hashlib
import json
from pathlib import Path
import subprocess

from images import png
from mesh import make_frames
from services import frame_header, packet


def label(text):
    return [len(text), *map(ord, text)]


def screen(x):
    def node(number, parent, role, name, hidden=0):
        fields = [number, parent, role, x, 12, 25, 16, 0, 0, 0, hidden] + [0]*10
        return fields + [len(name), len(name), 0, *map(ord, name)]
    # Only node 3 is selectable. Node 2 has a hidden parent, and a
    # repeated ID never shadows the first occurrence of that ID.
    ui = node(1, 0, 0, "", 1) + node(2, 1, 3, "Go✓") + node(3, 0, 3, "Go✓") + node(3, 0, 3, "Go✓")
    header = frame_header()
    header[159:161] = [4, len(ui)]
    return header + ui


def driver(path, cases):
    data = []
    exports = []
    abi = bytearray([8, len(cases)])
    at = 16
    for name, commands in cases:
        abi.extend([len(name), *name.encode(), 4, 6, 6, 6])
        body = []
        for command in commands:
            values = [1, *command]
            data.append(f'(data (i32.const {at}) "{packet(values)}")')
            body.append(f"local.get 0 i32.const {at} call $drive local.set $reply")
            if command[0] == 6:
                # The guest receives the actual snapshot, including the game schema.
                body.append("""local.get $reply i32.load i32.const 1 i32.ne if unreachable end
                    local.get $reply f32.load offset=4 f32.const 1 f32.ne if unreachable end""")
            at += 4*(1+len(values))
        exports.append(f"""(func (export "{name}") (param externref) (result i32) (local $reply i32)
                         {" ".join(body)} local.get $reply)""")
    wat = f"""(module
      (import "squid:host/1" "call_array_f32_array_f32" (func $drive (param externref i32) (result i32)))
      (memory (export "squid:memory") 1)
      (func (export "squid:allocate") (param i32) (result i32) i32.const 32768)
      (func (export "squid:reset"))
      {" ".join(data)}
      {" ".join(exports)})"""
    subprocess.run(["wat2wasm", "-", "-o", path], input=wat, text=True, check=True)
    section = b"\x09squid:abi" + abi + b"\x00"
    assert len(section) < 128
    path.write_bytes(path.read_bytes() + bytes([0, len(section)]) + section)


def check_scenarios(pen, directory):
    pen = Path(pen).resolve()
    root = Path(directory) / "scenario checkout"
    subprocess.run([pen, "new", root, "--plugin", "sample", "--entry", "src/game.wasm"], check=True)
    manifest = root / "pen.json"
    config = json.loads(manifest.read_text())
    config["plugins"] = {"sample": {"wasm": "compiler.wasm", "run": {"echo": "/bin/cat"}}}
    # A scenario always skips native reference tests.
    config["tests"] = {"rust": ["deliberately-absent/Cargo.toml"]}
    manifest.write_text(json.dumps(config))
    subprocess.run(["wat2wasm", Path(__file__).with_name("compiler.wat"), "-o", root / "compiler.wasm"],
                   check=True)
    make_frames(root / "src", screen(-10), screen(-5))
    source = root / "example.guest"
    out = root / "logs"
    golden = root / "references"
    key = "example-" + hashlib.sha256(source.name.encode()).hexdigest()[:8]
    mode = [] if pen.with_name("pen-gpu").is_file() else ["--software"]

    def invoke(*args, success=True):
        before = set(out.glob("run-*"))
        proc = subprocess.run([pen, "test-guest", "--session", source.name, "--out", out,
                               "--golden", golden, *mode, *args], cwd=root,
                              text=True, capture_output=True, timeout=60)
        assert proc.returncode == (0 if success else 1), proc
        [run] = set(out.glob("run-*")) - before
        assert (run / "game/game.wasm").read_bytes() == (root / "src/game.wasm").read_bytes()
        assert not (root / ".pen/runtime/game.wasm").exists()
        return run / key

    start = [0, 96, 64, 1, 0]
    screenshot = [8, 1, 0, *label("one")]
    actions = [start, [4, 3, 0, *label("Go✓")], [3, 3, 1, *label("Go✓")],
               [2, 3, 2, *label("Go✓")], [5, *label("KeyA")], [6], [1, 2],
               [7, *label("sample"), 2, 1, 2, 2, 1, 2], screenshot, [9]]
    driver(source, [("spec_first", actions), ("spec_second", actions)])
    run = invoke("--update", "--jobs", "4")
    again = invoke("--filter", "spec_first")
    assert not (again / "spec_second").exists()
    outputs = [run / "spec_first", run / "spec_second", again / "spec_first"]
    for folder in outputs:
        trace = json.loads((folder / "trace.json").read_text())
        assert trace["passed"] and trace["ticks"] == 10, trace
        assert trace["actions"][3]["pointer"] == [10, 20]
        assert trace["actions"][3]["before_tick"] == 1 and trace["actions"][3]["after_tick"] == 6
        assert json.loads((folder / "ui.json").read_text())[2]["name"] == "Go✓"
        assert (folder / "state.bin").read_bytes() == (folder / "initial.bin").read_bytes()
        assert (folder / "input.penrec").read_bytes() == (outputs[0] / "input.penrec").read_bytes()
    assert trace["actions"][-2]["rmse"] == 0
    print("[PASS] isolated scenario callbacks, stable clipped click, snapshots, goldens and replay inputs")

    (golden / key / "spec_first/one.png").write_bytes(png(96, 64, 8, 2, (b"\0"+b"\xff\0\xff"*96)*64))
    failed = invoke("--filter", "first", success=False) / "spec_first"
    for artifact in ("one.golden.png", "one.diff.png", "failure.png", "state.bin", "input.penrec"):
        assert (failed / artifact).is_file()
    assert "RMSE" in json.loads((failed / "trace.json").read_text())["error"]

    driver(source, [("spec_bad", [start, [7, *label("mismatch"), 1, 7, 1, 8]]),
                    ("spec_invalid", [start, [1]]),
                    ("spec_empty", [start, [9]]),
                    ("spec_late", [start, [7, 0, 0, 0], [9], [1, 1]])])
    run = invoke(success=False)
    for name, message in [("bad", "mismatch"), ("invalid", "3600"), ("empty", "no assertions"),
                          ("late", "after finish")]:
        trace = json.loads((run / f"spec_{name}/trace.json").read_text())
        assert not trace["passed"] and message in trace["error"] and trace["ticks"] == 0, trace
    print("[PASS] scenario differences and failure artifacts, truncated commands and finish requirements")
