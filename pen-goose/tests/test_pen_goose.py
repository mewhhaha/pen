#!/usr/bin/env python3
"""End-to-end verification suite for pen-goose (Goose + goosew + wtime-aot)."""
import glob
import hashlib
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import tarfile
from pathlib import Path
from asset_lint import check_lints
from edits import check_edits
from mods import check_mods
from state_adapter import check_adapter
from images import check_images, check_texture_command
from fonts import check_font
from play_checks import check_gameplay
from relay import check_relay
from spectate import check_spectate
from netplay import check_netplay
from transfer import check_push, check_pushed_game
from material_panel import check_materials
from tool_pictures import check_slots, check_tool_pictures
from guest_probe import check_probe
from report_cases import check_reports
from semantic import check_semantic
from system_trace import check_systems, check_system_pages
from remote_tools import check_capture, check_compiler_log, check_development_history, check_overlay, check_remote
from accessibility import check_tree
from mesh import check_sparse_mesh
from simd import check_simd
from ui_audit import check_audit
from gltf import check_scene_import
from loudness import check_loudness
from packed import check_packed, check_baked_meshlets
from packing import check_packing
from pipeline import check_pipeline
from patches import check_patches
from aot import check_game_aot, check_plain_abi
from traps import check_traps
from guest_symbols import check_guest_symbols
from dev import check_deadline, check_dev, check_recovery
from live import check_live
from retained import check_retained
from packets import check_packet_errors, check_packets_and_bench
from services import check_services, check_tail_exchange, check_worker_package, check_worker_slots, fnv, make_guest, recorded_events
from shipping import check_optimization
from scenarios import check_scenarios
from visual import check_visual
from plugins import check_plugins, check_compiler, check_checkout_tool

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
PEN_GOOSE_DIR = os.path.join(REPO_ROOT, "pen-goose")
PEN_GOOSE = os.path.join(PEN_GOOSE_DIR, "out", "pen")
PEN_GOOSE_BIN = os.path.join(PEN_GOOSE_DIR, "out", "pen-bin")
PEN_GOOSE_WASM = os.path.join(PEN_GOOSE_DIR, "out", "pen.wasm")


def run(cmd, cwd=REPO_ROOT, check=True):
    res = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    if check and res.returncode != 0:
        raise AssertionError(
            f"command failed ({res.returncode}): {' '.join(map(str, cmd))}\n"
            f"stdout:\n{res.stdout}\nstderr:\n{res.stderr}"
        )
    return res


def sha256_file(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def check_guest_memory(tmp, *hosts):
    # Gdev grows in small steps and retains live state across memory.grow.
    # Exercise the whole interpreter allowance, including a refused grow.
    game = Path(tmp) / "growing"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    make_guest(game, [], declarations="""
        (func $grow (local $old i32)
          (loop $page
            (local.set $old (memory.size))
            (if (i32.ne (memory.grow (i32.const 1)) (local.get $old)) (then unreachable))
            (if (i32.load8_u (i32.shl (local.get $old) (i32.const 16))) (then unreachable))
            (i32.store8 (i32.shl (local.get $old) (i32.const 16)) (i32.const 55))
            (br_if $page (i32.lt_u (memory.size) (i32.const 4096))))
          (if (i32.ne (memory.grow (i32.const 1)) (i32.const -1)) (then unreachable))
          (if (i32.ne (i32.load8_u (i32.const 131072)) (i32.const 55)) (then unreachable)))
        (start $grow)
    """)
    for host in hosts:
        run([host, "--allow-files", game, "--", "--headless", "--game", game,
             "--frames", "2", "--data", game / "data"], cwd=game)
    print("[PASS] CLI and player retain guest memory across growth to 256 MiB and a refused page")


def check_arguments(pen, game, tmp):
    root = Path(tmp) / "arguments"
    root.mkdir()

    def reject(args, message):
        result = subprocess.run([pen, *args], cwd=root, text=True, capture_output=True, timeout=15)
        assert result.returncode == 1 and message in result.stderr, result

    # A misplaced option used to build a package anyway. A missing --out
    # value could even turn the next flag into its output directory.
    reject(["build", "--game", game, "--out", "bad", "--frames", "3"], "--frames is for pen")
    reject(["build", "--game", game, "--out", "--web"], "--out takes a value")
    assert not (root / "bad").exists() and not (root / "--web").exists()
    reject(["tset"], "did you mean test?")
    reject(["run", "--frame=3"], "did you mean --frames?")
    reject(["run", "--port", "8000"], "--port is for pen web and pen test")
    reject(["dev", "--overlay=1"], "--overlay takes no value")
    reject(["test", "one.json", "two.json"], "two.json")
    reject(["run", "--project", "missing", "--script", "bogus=1"], "unknown script step bogus=1")
    for step in ("glide=1,2,4294967296", "wait=4294967296", "press=unknown", "wheel=1,2",
                 "wheel=1,2,x", "console=2.1", "console=1,2,3", "console=1,x", "save=", "load="):
        result = run([pen, "packets", "out", "--game", game, "--frames", "1", "--script", step],
                     cwd=root, check=False)
        assert result.returncode == 1 and not (root / "out").exists(), (step, result)
    print("[PASS] argument checks precede builds, project loading and packet writes")


def check_recent(pen, bundle, tmp):
    # The inline steps run before both files. The half-second replay on
    # tick 72 starts at checkpoint 30, crossing an embedded save load.
    root = Path(tmp) / "recent"
    root.mkdir()
    play = [pen, "run", "--game", bundle, "--headless", "--size", "320x240"]
    inline = "down=ArrowRight wait=5"
    earlier = "wait=34 save=quick wait=7 load=quick up=ArrowRight wait=22"
    (root / "setup").write_text(earlier + " # no final newline")
    (root / "travel").write_text("replay=0.5 wait=46")
    run([*play, "--script-file", "setup", "--script", inline, "--script-file", "travel",
         "--trace", "live", "--record-input", "history"], cwd=root)
    (root / "quick").unlink()
    run([*play, "--replay", "history", "--trace", "after"], cwd=root)
    run([*play, "--script", f"{inline} {earlier} wait=5", "--trace", "reference"], cwd=root)
    reference = (root / "reference").read_bytes().splitlines()
    assert len(reference) == 77, len(reference)
    assert (root / "live").read_bytes().splitlines() == reference[:72] + reference[30:]
    assert (root / "after").read_bytes().splitlines() == reference

    # A shorter limit copies the prefix. A longer one continues live at
    # zero delta, and the newly recorded timeline still includes the load.
    for count in (24, 92):
        run([*play, "--replay", "history", "--frames", str(count), "--trace", "played",
             "--record-input", "copy"], cwd=root)
        played = (root / "played").read_bytes().splitlines()
        assert len(played) == count and played[:77] == reference[:count]
        run([*play, "--replay", "copy", "--trace", "copied"], cwd=root)
        assert (root / "copied").read_bytes().splitlines() == played
    run([*play, "--replay", "history", "--script", "wait=5 shot=one wait=3",
         "--shots", "shots", "--trace", "scripted"], cwd=root)
    assert (root / "scripted").read_bytes().splitlines() == reference[:9]
    assert (root / "shots/one.png").is_file()

    # Jump forward in the retained future while paused. The recording
    # must keep every input between the rewind point and the new cursor.
    run([*play, "--script", "wait=140 pause rewind=88 replay=0.5 wait=55",
         "--trace", "jumping", "--record-input", "jumped"], cwd=root)
    final = {int(row.split()[0]): row for row in (root / "jumping").read_bytes().splitlines()}
    assert len(final) == 146
    run([*play, "--replay", "jumped", "--trace", "final"], cwd=root)
    assert (root / "final").read_bytes().splitlines() == [final[i] for i in range(146)]

    # At two ticks per second the 30-second history covers two checkpoint
    # intervals. Frame 90 has not run yet, so rewinding to 30 still has
    # the checkpoint at zero for redrawing the preceding picture.
    run([*play, "--fps", "2", "--frames", "212", "--trace", "slow",
         "--record-input", "full"], cwd=root)
    slow = (root / "slow").read_bytes().splitlines()
    for mode in (["--fps", "2"], ["--replay", "full"]):
        run([*play, *mode, "--script", "wait=90 rewind=60 step=7 resume wait=32",
             "--trace", "edge"], cwd=root)
        assert (root / "edge").read_bytes().splitlines() == slow[:90] + slow[:70]
        # Once the target has expired, a failed rewind must preserve the cursor.
        result = run([*play, *mode, "--script", "wait=157 rewind=120 step=5 resume wait=20",
                      "--trace", "expired"], cwd=root)
        assert "history starts at frame 90" in result.stderr, result
        assert (root / "expired").read_bytes().splitlines() == slow[:183]
    run([*play, "--replay", "full", "--frames", "291", "--script", "wait=212 replay=48 wait=72",
         "--trace", "back"], cwd=root)
    back = (root / "back").read_bytes().splitlines()
    assert back[:274] == slow + slow[150:]
    # The first live input after both replays has zero elapsed time and
    # no queued asset events. Its output still shows the last recorded tick.
    empty_input = fnv(struct.pack("<5f", 0, 320, 240, 0, 0))
    assert back[274].split() == [b"212", f"{empty_input:016x}".encode(), slow[-1].split()[2]]
    for value in ("0", "-1", "later"):
        failed = run([*play, "--script", f"replay={value}"], cwd=root, check=False)
        assert failed.returncode and "replay" in failed.stderr, failed
    print("[PASS] multiple script files, timed replay across loads and return to live input")


def ensure_rust_guest_bundle(tmp_dir):
    rg_dir = os.path.join(REPO_ROOT, "examples", "rust-guest")
    wasm_path = os.path.join(
        rg_dir, "target", "wasm32-unknown-unknown", "release", "rust_guest.wasm"
    )
    mod_path = os.path.join(
        rg_dir, "target", "wasm32-unknown-unknown", "release", "sticky_arrows.wasm"
    )
    if not (os.path.exists(wasm_path) and os.path.exists(mod_path)):
        run(
            [
                "cargo",
                "build",
                "--release",
                "--workspace",
                "--lib",
                "--target",
                "wasm32-unknown-unknown",
            ],
            cwd=rg_dir,
        )
    bundle_dir = os.path.join(tmp_dir, "rust-guest")
    os.makedirs(os.path.join(bundle_dir, "assets"), exist_ok=True)
    shutil.copy2(wasm_path, os.path.join(bundle_dir, "game.wasm"))
    assets_src = os.path.join(rg_dir, "assets")
    for name in os.listdir(assets_src):
        shutil.copy2(
            os.path.join(assets_src, name), os.path.join(bundle_dir, "assets", name)
        )
    with open(os.path.join(bundle_dir, "game.json"), "w") as f:
        json.dump({"name": "gather", "title": "Gather"}, f)
    return bundle_dir, mod_path


def find_rust_pen():
    candidates = [
        os.path.join(REPO_ROOT, "target", "release", "pen"),
        os.path.expanduser("~/.local/bin/pen"),
        shutil.which("pen") or "",
    ]
    for c in candidates:
        if c and os.path.isfile(c) and os.access(c, os.X_OK):
            return c
    return None


def make_test_glb(path):
    """Creates a minimal valid GLB 2.0 binary with one triangle and one material."""
    positions = struct.pack("<9f", 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0)
    indices = struct.pack("<3H", 0, 1, 2)
    bin_data = positions + indices
    while len(bin_data) % 4 != 0:
        bin_data += b"\x00"
    gltf = {
        "asset": {"version": "2.0"},
        "scene": 0, "scenes": [{"nodes": [0]}], "nodes": [{"mesh": 0}],
        "buffers": [{"byteLength": len(bin_data)}],
        "bufferViews": [
            {"buffer": 0, "byteOffset": 0, "byteLength": len(positions)},
            {"buffer": 0, "byteOffset": len(positions), "byteLength": len(indices)},
        ],
        "accessors": [
            {
                "bufferView": 0,
                "componentType": 5126,
                "count": 3,
                "type": "VEC3",
            },
            {
                "bufferView": 1,
                "componentType": 5123,
                "count": 3,
                "type": "SCALAR",
            },
        ],
        "meshes": [
            {"primitives": [{"attributes": {"POSITION": 0}, "indices": 1}]}
        ],
        "materials": [
            {"pbrMetallicRoughness": {"baseColorFactor": [0.2, 0.6, 0.9, 1.0]}}
        ],
    }
    json_bytes = json.dumps(gltf).encode("utf-8")
    while len(json_bytes) % 4 != 0:
        json_bytes += b" "
    total_len = 12 + 8 + len(json_bytes) + 8 + len(bin_data)
    header = struct.pack("<4sII", b"glTF", 2, total_len)
    jchunk = struct.pack("<II", len(json_bytes), 0x4E4F534A) + json_bytes
    bchunk = struct.pack("<II", len(bin_data), 0x004E4942) + bin_data
    with open(path, "wb") as f:
        f.write(header + jchunk + bchunk)


def make_squid_tests_wasm(path, *, fail=False, export="t_pass", label="check passes"):
    """Synthesizes a minimal Wasm module with a squid:tests v1 custom section."""
    def uleb(n):
        out = bytearray()
        while True:
            b = n & 0x7F
            n >>= 7
            if n:
                out.append(b | 0x80)
            else:
                out.append(b)
                return bytes(out)

    def sec(sid, payload):
        return bytes([sid]) + uleb(len(payload)) + payload

    def name_b(s):
        b = s.encode("utf-8")
        return uleb(len(b)) + b

    # Types: 0: () -> i32, 1: () -> ()
    type_sec = sec(1, uleb(2) + b"\x60\x00\x01\x7f" + b"\x60\x00\x00")
    func_sec = sec(3, uleb(2) + uleb(0) + uleb(1))
    exp_sec = sec(
        7,
        uleb(2)
        + name_b(export) + b"\x00" + uleb(0)
        + name_b("t_trap") + b"\x00" + uleb(1),
    )
    # Truncating signed remainders keep the dividend's sign at both widths.
    body0 = (
        b"\x00"
        b"\x41\x7b\x41\x02\x6f\x41\x7f\x46"  # (-5 rem_s 2) == -1
        b"\x42\x79\x42\x7d\x81\x42\x7f\x51"  # (-7 rem_s -3) == -1
        b"\x71\x0b"  # i32.and, end
    )
    if fail:
        body0 = b"\x00\x41\x00\x0b"  # i32.const 0
    body1 = b"\x00\x00\x0b"      # local_cnt=0, unreachable, end
    code_sec = sec(10, uleb(2) + uleb(len(body0)) + body0 + uleb(len(body1)) + body1)
    # squid:tests custom section v1
    tests_payload = (
        b"\x01"  # version 1
        + uleb(2)
        + b"\x00" + name_b(export) + name_b(label) + name_b("test.sq") + uleb(1)
        + b"\x01" + name_b("t_trap") + name_b("trap passes") + name_b("test.sq") + uleb(2)
    )
    custom_sec = sec(0, name_b("squid:tests") + tests_payload)
    with open(path, "wb") as f:
        f.write(b"\x00asm\x01\x00\x00\x00" + type_sec + func_sec + exp_sec + code_sec + custom_sec)


def check_development_paths(tmp, bundle):
    # A linked asset checkout and a path relative to the working directory
    # should boot exactly the same game as the bundle's own assets.
    root = Path(tmp) / "linked checkout"
    root.mkdir()
    bundle = Path(bundle)
    assets = bundle / "assets"
    shutil.copyfile(bundle / "game.wasm", root / "game.wasm")
    (root / "assets").symlink_to(assets, target_is_directory=True)
    (root / "relative").symlink_to(Path("..") / bundle.name / "assets", target_is_directory=True)
    (root / "local").mkdir()
    shutil.copytree(assets, root / "local" / "assets")
    args = ["--game", root, "--frames", "2", "--headless", "--data", root / "data"]
    expected = root / "expected"
    scoped = [PEN_GOOSE_BIN, "--allow-files", root, "--"]
    run([*scoped, *args, "--assets", "local/assets", "--trace", expected], cwd=root)
    assert len(expected.read_text().splitlines()) == 2
    for i, path in enumerate(["assets", "relative", Path("..") / bundle.name / "assets"]):
        trace = root / f"result-{i}"
        run([PEN_GOOSE, *args, "--assets", path, "--trace", trace], cwd=root)
        assert trace.read_bytes() == expected.read_bytes(), path
        denied = run([*scoped, *args, "--assets", path], cwd=root, check=False)
        assert denied.returncode and "cannot read catalog" in denied.stderr, (path, denied)
    print("[PASS] linked assets and parent paths in development, scoped player grants")


def check_player(tmp, bundle):
    # Package a checkout, including a nested asset whose path needs the ustar prefix.
    project = Path(tmp) / "player-project"
    runtime = project / ".pen/runtime"
    runtime.mkdir(parents=True)
    shutil.copyfile(Path(bundle) / "game.wasm", runtime / "game.wasm")
    assets = project / "src/assets"
    shutil.copytree(Path(bundle) / "assets", assets)
    asset = assets / ("sub" * 24) / ("asset" * 8)
    asset.parent.mkdir()
    asset.write_bytes(b"nested")
    (project / "pen.json").write_text(json.dumps({
        "game": {"name": "sample"}, "compiler": {"plugin": "unavailable"},
        "plugins": {"unavailable": {"run": {"program": "local-path"}}},
    }))
    (project / "src/main.sq").write_text("private source")
    (project / "src/text.json").write_text('{"title":"Start"}')
    presets = {
        "lanes": {"effects": 12, "scale": 2, "samples": 0},
        "presets": {"medium": {"effects": 1, "samples": 4}, "low": {"scale": 0.75}},
    }
    (project / "src/presets.json").write_text(json.dumps(presets))
    locales = project / "src/locales"
    locales.mkdir()
    for tag in ["sv", "pt-BR", "index"]:
        (locales / (tag + ".json")).write_text("{}")
    (locales / "notes.txt").write_text("private draft")
    archive = Path(tmp) / "game.tar"
    dest = Path(tmp) / "extracted"
    dest.mkdir()
    run([PEN_GOOSE, "build", "--game", str(project), "--out", str(archive)])
    with tarfile.open(archive) as package:
        expected = {"pen", "LICENSE-RayDenoiser", "game/game.json", "game/game.wasm", "game/text.json",
                    "game/assets/scenes.json", "game/presets.json",
                    "game/locales/sv.json", "game/locales/pt-BR.json", "game/locales/index.json"}
        assert json.load(package.extractfile("game/locales/index.json")) == ["pt-BR", "sv"]
        expected.update("game/assets/" + f.relative_to(assets).as_posix()
                        for f in assets.rglob("*") if f.is_file())
        assert set(package.getnames()) == expected, set(package.getnames()) ^ expected
        notice = Path(PEN_GOOSE_DIR) / "LICENSE-RayDenoiser"
        assert package.extractfile(notice.name).read() == notice.read_bytes()
        assert package.getmember("pen").mode == 0o755
        package.extractall(dest, filter="data")
    # Failure after a batch is written must preserve the previous archive.
    previous = archive.read_bytes()
    # A shipped player can be reused. A CLI, stale player, or mismatched
    # target must fail without overwriting the old archive.
    runtime = dest / "pen"
    triple = os.uname().machine + "-unknown-linux-gnu"
    base = [PEN_GOOSE, "build", "--game", str(project), "--out", str(archive)]
    run([*base, "--runtime", str(runtime), "--target", triple])
    assert archive.read_bytes() == previous
    stale = Path(tmp) / "old player"
    old = runtime.read_bytes()
    stale.write_bytes(old[:-1] + (b"0" if old[-1:] != b"0" else b"1"))
    for source, target, reason in (
        (PEN_GOOSE_BIN, triple, "compatibility mark"),
        (stale, triple, "incompatible Goose player"),
        (runtime, "wasm32-unknown-unknown", "does not match"),
    ):
        result = run([*base, "--runtime", str(source), "--target", target], check=False)
        assert result.returncode and reason in result.stderr, result
        assert archive.read_bytes() == previous
    print("[PASS] matched native runtime, incompatible player, target and archive preservation")
    invalid = assets / ("x" * 110)
    invalid.write_bytes(b"invalid ustar name")
    failed = run([PEN_GOOSE, "build", "--game", str(project), "--out", str(archive)], check=False)
    assert failed.returncode and "ustar path too long" in failed.stderr, failed
    assert archive.read_bytes() == previous and not list(archive.parent.glob(".pen-build-*"))
    invalid.unlink()
    # Release times apply to the root, nested directories, and archive
    # members. An invalid replacement must leave the published build intact.
    for output, epoch in [(Path(tmp) / "release with space", 0), (archive, 1764000000)]:
        cmd = [PEN_GOOSE, "build", "--game", project, "--out", output, "--no-optimize"]
        subprocess.run(cmd, check=True, env={**os.environ, "SOURCE_DATE_EPOCH": f" +{epoch} "})
        paths = [output, *output.rglob("*")]
        assert all(p.stat().st_mtime_ns == epoch * 10**9 for p in paths)
        if output == archive:
            with tarfile.open(output) as package:
                assert {m.mtime for m in package} == {epoch}
        failed = subprocess.run(cmd, capture_output=True, env={**os.environ, "SOURCE_DATE_EPOCH": "-1"})
        assert failed.returncode and b"SOURCE_DATE_EPOCH" in failed.stderr, failed
        assert all(p.stat().st_mtime_ns == epoch * 10**9 for p in paths)
    print("[PASS] reproducible release directory and tar timestamps, including the Unix epoch")
    assert json.loads((dest / "game/game.json").read_text()) == {"name": "sample"}
    assert (dest / "game/assets" / asset.relative_to(assets)).read_bytes() == b"nested"
    assert b"pen:plugin/compiler" not in (dest / "pen").read_bytes()
    player = ["./pen", "--allow-files", ".", "--", "--data", "data"]
    live = run([*player, "--frames", "4", "--size", "320x240", "--record-input", "live.penrec",
                "--shot", "live.png"], cwd=dest)
    replay = run([*player, "--size", "320x240", "--replay", "live.penrec", "--shot", "replay.png"], cwd=dest)
    assert "frames=4" in live.stdout and "frames=4" in replay.stdout
    assert (dest / "live.png").read_bytes() == (dest / "replay.png").read_bytes()
    print("[PASS] standalone Linux player, archive contents, recording and replay")
    # The shipped player reads sparse lanes from the packaged presets.
    # An omitted headless tier keeps defaults. A new profile must never
    # create a preferences file or override settings the player saved.
    def preferences(file):
        return [(int(e[1]), e[2]) for e in next(recorded_events(dest / file)) if e[0] == 10 and e[1] < 64]

    def first_run(tier):
        return subprocess.run(
            ["./pen", "--allow-files", ".", "--allow-env", "PEN_GRAPHICS_TIER", "--", "--data", "data",
             "--frames", "1", "--size", "320x240", "--record-input", "first.penrec"],
            cwd=dest, capture_output=True, text=True, check=True, env={**os.environ, "PEN_GRAPHICS_TIER": tier},
        )

    assert preferences("live.penrec") == []
    for tier in ("high", "handheld", "medium"):
        assert "the medium preset" in first_run(tier).stderr
        assert preferences("first.penrec") == [(0, 4), (12, 1)]
    for tier in ("low", "software", "auto"):
        assert "the low preset" in first_run(tier).stderr
        assert preferences("first.penrec") == [(2, 0.75)]
    stored = dest / "data/preferences.json"
    assert not stored.exists()
    stored.parent.mkdir(exist_ok=True)
    stored.write_text("[2, 1]")
    assert "graphics:" not in first_run("high").stderr
    assert preferences("first.penrec") == [(0, 2), (1, 1)]
    stored.unlink()
    presets["presets"]["low"]["missing"] = 2
    (dest / "game/presets.json").write_text(json.dumps(presets))
    assert "no preset" in first_run("medium").stderr and preferences("first.penrec") == []
    print("[PASS] packaged sparse graphics preferences, tier fallback, saved settings and invalid presets")
    # The profiler stops after one warm-up and three measured frames.
    # A shorter smoke setting must not override an explicit frame count.
    settings = dict(PEN_PROFILE_FRAMES="3", PEN_PROFILE_WARMUP="1", PEN_FRAME_TIMES="1",
                    PEN_TRACE_OUT="profiles/clock.json", PEN_SMOKE_FRAMES="2")
    argv = ["./pen", "--allow-files", "."]
    for key in settings:
        argv.extend(["--allow-env", key])
    argv.extend(["--", "--data", "data", "--size", "320x240"])
    profiled = subprocess.run([*argv, "--frames", "9", "--record-input", "profile.penrec"],
                              cwd=dest, text=True, capture_output=True, env={**os.environ, **settings}, check=True)
    assert "profile of 3 frames (medians, ms)" in profiled.stderr and "frames=4" in profiled.stdout
    assert (dest / "live.penrec").read_bytes() == (dest / "profile.penrec").read_bytes()
    lines = [line for line in profiled.stderr.splitlines() if line.startswith("frame ")]
    assert len(lines) == 4 and lines[-1].startswith("frame 4: guest ")
    trace = json.loads((dest / settings["PEN_TRACE_OUT"]).read_bytes())
    events = trace["traceEvents"]
    assert trace["displayTimeUnit"] == "ms" and len(events) == 33
    names = "frame guest wait decode validate render acquire present pace housekeeping packet_bytes".split()
    for i in range(3):
        group = events[11*i:11*i+11]
        assert [event["name"] for event in group] == names
        assert group[0]["ts"] == group[1]["ts"] == group[2]["ts"] == group[-1]["ts"]
        assert group[0]["ts"] > events[11*i-11]["ts"] if i else group[0]["ts"] == 0
        assert all(e["ph"] == "X" and e["args"]["frame"] == i and e["dur"] >= 0 for e in group[:-1])
        assert group[-1]["ph"] == "C" and group[-1]["args"]["bytes"] >= 266*4
    smoke = subprocess.run(argv, cwd=dest, capture_output=True, text=True, check=True,
                           env={**os.environ, "PEN_SMOKE_FRAMES": "2"})
    assert "frames=2" in smoke.stdout
    print("[PASS] packaged profile, trace intervals, unchanged recording and smoke frame limit")


def main():
    assert os.path.isfile(PEN_GOOSE_WASM), f"missing {PEN_GOOSE_WASM}; run pen-goose/build.sh"
    assert os.path.isfile(PEN_GOOSE_BIN), f"missing {PEN_GOOSE_BIN}; run pen-goose/build.sh"

    # 1. Version & help
    r = run([PEN_GOOSE, "--version"])
    assert "pen-goose" in r.stdout and "wtime-aot" in r.stdout
    r = run([PEN_GOOSE, "--help"])
    assert "packets DIR" in r.stdout and "codegen" in r.stdout
    print("[PASS] version & help")

    with tempfile.TemporaryDirectory(dir="/var/tmp", prefix="pen-goose-suite-") as tmp:
        os.environ["XDG_DATA_HOME"] = os.path.join(tmp, "user-data")
        for variable in ("PEN_COLOR_FILTER", "PEN_TEXT_SCALE", "PEN_REDUCED_MOTION"):
            os.environ.pop(variable, None)
        bundle_dir, mod_path = ensure_rust_guest_bundle(tmp)
        check_arguments(PEN_GOOSE, bundle_dir, tmp)
        check_development_paths(tmp, bundle_dir)
        game_wasm = os.path.join(bundle_dir, "game.wasm")

        # Rust Pen, a fresh data directory with both preference files,
        # and a settled headless renderer. Includes the initial snapshot.
        data = Path(tmp) / "settings"
        data.mkdir()
        (data / "preferences.json").write_text("[0.25,3]")
        (data / "engine-preferences.json").write_text(json.dumps({
            "text_scale": 1.5, "color_filter": "achromatopsia", "filter_strength": 1, "reduced_motion": True,
        }))
        recording = data / "live.penrec"
        run([PEN_GOOSE, "run", bundle_dir, "--data", data, "--size", "320x240",
             "--frames", "2", "--record-input", recording])
        assert sha256_file(recording) == "20310531af8a7af4aa3618956f936d17775ba7def764ad131947a360847f069a"
        print("[PASS] live recording matches settled Rust startup, preferences and asset events")
        fast = data / "fast.penrec"
        run([PEN_GOOSE, "run", bundle_dir, "--data", data, "--size", "320x240",
             "--frames", "2", "--no-settle", "--record-input", fast])
        settled_first, settled_second = recorded_events(recording)
        fast_first, fast_second = recorded_events(fast)
        assert not any(ev[0] == 8 for ev in fast_first)
        assert fast_first + fast_second == settled_first + settled_second
        assert fast_second and all(ev[0] == 8 for ev in fast_second)
        run([PEN_GOOSE, "run", bundle_dir, "--size", "320x240", "--settle", "--replay", fast])
        print("[PASS] immediate play defers the first asset events and preserves preferences")

        # 2. Inspect Wasm & SHA-256
        r = run([PEN_GOOSE, "inspect", game_wasm])
        assert "abi: pen:guest/1 v1" in r.stdout
        assert f"sha256: {sha256_file(game_wasm)}" in r.stdout
        r = run([PEN_GOOSE, "inspect", mod_path])
        assert "abi: pen:mod v1" in r.stdout
        print("[PASS] inspect wasm & mod")

        # 3. Run + 2D SDF PNG rendering + mod execution
        shots_dir = os.path.join(tmp, "shots")
        r = run([
            PEN_GOOSE, f"--game={bundle_dir}", "--headless", "--size=320x240",
            f"--shots={shots_dir}",
            "--script=shot=start down=ArrowRight wait=50", "--script", "up=ArrowRight shot=moved quit",
        ])
        assert "shots=2" in r.stdout and "rejected=0" in r.stdout
        start_png = os.path.join(shots_dir, "start.png")
        moved_png = os.path.join(shots_dir, "moved.png")
        assert os.path.getsize(start_png) > 1000
        assert sha256_file(start_png) != sha256_file(moved_png)

        r = run([
            PEN_GOOSE, "--game", bundle_dir, "--mod", mod_path, "--headless",
            "--size", "320x240", "--shots", shots_dir,
            "--script", "key=ArrowRight wait=50 shot=sticky quit",
        ])
        sticky_png = os.path.join(shots_dir, "sticky.png")
        assert sha256_file(sticky_png) != sha256_file(start_png)
        print("[PASS] headless run, 2D rendering, and mod chaining")

        check_mods(tmp, PEN_GOOSE, bundle_dir, run)
        check_texture_command(tmp, PEN_GOOSE, run)
        check_font(tmp, PEN_GOOSE, run)
        check_images(tmp, bundle_dir, lambda game, shot: run([
            PEN_GOOSE, "run", str(game), "--size", "320x240", "--frames", "1", "--shot", str(shot),
        ]), encoder=lambda src: run([PEN_GOOSE, "texture", str(src)]))

        # A step after rewind must reuse the recorded key press and release.
        # Resume then abandons the last two ticks and writes a new suffix.
        trace = Path(tmp) / "diagnostics" / "timeline.txt"
        branch = Path(tmp) / "branch.penrec"
        run([PEN_GOOSE, "run", bundle_dir, "--trace", trace, "--record-input", branch,
             "--script", "wait=6 down=ArrowRight wait=1 up=ArrowRight wait=2 rewind=6 step=4 resume wait=1"])
        ticks = trace.read_text().splitlines()
        assert [int(t.split()[0]) for t in ticks] == [*range(11), *range(11)]
        assert ticks[:9] == ticks[11:20] and ticks[6].split()[1] != ticks[7].split()[1]
        run([PEN_GOOSE, "run", bundle_dir, "--replay", branch, "--trace", trace])
        assert trace.read_text().splitlines() == ticks[11:]
        # Independently hash the exact f32 bytes from the surviving branch.
        data = branch.read_bytes()
        offset = 28 + 4 * struct.unpack_from("<I", data, 16)[0]
        for tick in ticks[11:]:
            size = 4 * struct.unpack_from("<I", data, offset)[0]
            assert tick.split()[1] == f"{fnv(data[offset+4:offset+4+size]):016x}"
            offset += size + 12
        assert offset == len(data)
        print("[PASS] per-tick trace, rewind, stepping recorded events and branching")

        # 4. Recording, replay, and diverge determinism
        rec_path = os.path.join(tmp, "play.penrec")
        r1 = run([
            PEN_GOOSE, "--game", bundle_dir, "--headless", "--size", "320x240",
            "--record-input", rec_path,
            "--script", "down=ArrowRight wait=30 up=ArrowRight down=ArrowDown wait=15 up=ArrowDown quit",
        ])
        ri = run([PEN_GOOSE, "inspect", rec_path])
        assert "recording:" in ri.stdout and "schema=1" in ri.stdout
        r2 = run([
            PEN_GOOSE, "--game", bundle_dir, "--headless", "--size", "320x240",
            "--replay", rec_path,
        ])
        fnv1 = [tok for tok in r1.stdout.split() if tok.startswith("fnv1a=")][0]
        fnv2 = [tok for tok in r2.stdout.split() if tok.startswith("fnv1a=")][0]
        assert fnv1 == fnv2, f"replay FNV-1a mismatch: {fnv1} vs {fnv2}"
        rd = run([PEN_GOOSE, "diverge", rec_path, "--game", bundle_dir])
        assert "IDENTICAL across all" in rd.stdout
        print(f"[PASS] record, replay & diverge ({fnv1})")

        # 5. Rewind & GDEVSAVE save/load determinism
        rw_dir = os.path.join(tmp, "rewind-shots")
        save_path = os.path.join(tmp, "mid.save")
        run([
            PEN_GOOSE, "--game", bundle_dir, "--headless", "--size", "320x240",
            "--shots", rw_dir,
            "--script",
            f"down=ArrowRight wait=20 shot=before wait=20 rewind=20 shot=rewound resume save={save_path} wait=10 load={save_path} quit",
        ])
        assert sha256_file(os.path.join(rw_dir, "before.png")) == sha256_file(
            os.path.join(rw_dir, "rewound.png")
        ), "rewound frame did not match before frame pixel-for-pixel"
        rs = run([PEN_GOOSE, "inspect", save_path])
        assert "save:" in rs.stdout and "schema=1" in rs.stdout and "lanes=14" in rs.stdout
        print("[PASS] rewind=N and GDEVSAVE save/load")

        # Rewind discards the old future. Loads must replay from the recording
        # even after the original quicksave disappears.
        travel = os.path.join(tmp, "travel.penrec")
        copy = os.path.join(tmp, "copy.penrec")
        for script, expected_frames in [
            ("down=ArrowRight wait=20 up=ArrowRight wait=4 rewind=21 resume wait=4", 10),
            (f"down=ArrowRight wait=5 save={save_path} wait=26 load={save_path} wait=4", 38),
            ("down=ArrowRight wait=65 rewind=5 resume wait=8", 70),
            ("down=ArrowRight wait=71 rewind=12 resume wait=9 rewind=6 resume wait=4", 69),
        ]:
            live = run([PEN_GOOSE, "run", bundle_dir, "--script", script, "--record-input", travel])
            if "load=" in script:
                os.unlink(save_path)
            replay = run([PEN_GOOSE, "run", bundle_dir, "--replay", travel, "--record-input", copy])
            assert f"frames={expected_frames} " in replay.stdout, (script, replay.stdout)
            assert sha256_file(copy) == sha256_file(travel)
            assert live.stdout.split()[2] == replay.stdout.split()[2], (script, live.stdout, replay.stdout)
        with open(travel, "rb") as f:
            data = f.read()
        # A partial trailing frame is recoverable, unknown flags are malformed.
        with open(copy, "wb") as f:
            f.write(data[:-1])
        assert "frames=68 " in run([PEN_GOOSE, "run", bundle_dir, "--replay", copy]).stdout
        with open(copy, "wb") as f:
            f.write(data[:-8] + struct.pack("<II", 2, 0))
        assert run([PEN_GOOSE, "run", bundle_dir, "--replay", copy], check=False).returncode != 0
        print("[PASS] branched recordings, embedded saves and truncated replay")
        check_guest_memory(tmp, PEN_GOOSE_BIN, Path(PEN_GOOSE).with_name("player-bin"))
        check_recent(PEN_GOOSE, bundle_dir, tmp)

        check_visual(PEN_GOOSE, bundle_dir, tmp)
        check_overlay(PEN_GOOSE, tmp)
        check_tool_pictures(PEN_GOOSE, tmp)
        check_audit(PEN_GOOSE, tmp)
        check_tree(PEN_GOOSE, Path(tmp))
        check_sparse_mesh(PEN_GOOSE, Path(tmp))
        check_systems(PEN_GOOSE, tmp)
        if Path(PEN_GOOSE).resolve().with_name("pen-guest").is_file():
            check_systems(PEN_GOOSE, tmp, "--aot")
        if Path(PEN_GOOSE).with_name("pen-socket").is_file():
            check_relay(PEN_GOOSE)
            check_spectate(PEN_GOOSE, bundle_dir, tmp)
            check_netplay(PEN_GOOSE, bundle_dir, tmp)
            check_push(PEN_GOOSE, tmp)
            check_pushed_game(PEN_GOOSE, tmp, bundle_dir)
            check_compiler_log(PEN_GOOSE, tmp)
            check_remote(PEN_GOOSE, tmp)
            check_development_history(PEN_GOOSE, tmp)
            check_capture(PEN_GOOSE, tmp)
            check_system_pages(PEN_GOOSE, tmp)
            check_semantic(PEN_GOOSE, tmp)
            check_probe(PEN_GOOSE, Path(tmp) / "probe")
            if Path(PEN_GOOSE).resolve().with_name("pen-guest").is_file():
                check_system_pages(PEN_GOOSE, tmp, "--aot")
                check_probe(PEN_GOOSE, Path(tmp) / "probe-aot", "--aot")
            check_materials(PEN_GOOSE, Path(tmp))
            check_slots(PEN_GOOSE, tmp)
        check_patches(PEN_GOOSE, bundle_dir, tmp, find_rust_pen())

        check_packets_and_bench(PEN_GOOSE, bundle_dir, tmp)
        check_packet_errors(PEN_GOOSE, tmp)

        # 8. New + check
        new_dir = os.path.join(tmp, "new-game")
        run([PEN_GOOSE, "new", new_dir, "--name", "demo"])
        rc1 = run([PEN_GOOSE, "check", "--project", new_dir])
        assert "0 error(s)" in rc1.stdout
        rc2 = run([PEN_GOOSE, "check", "--assets-only", "--project", os.path.join(REPO_ROOT, "examples", "bounce")])
        assert "0 error(s)" in rc2.stdout
        print("[PASS] new + check")
        check_lints(tmp, run, PEN_GOOSE)
        check_loudness(tmp, PEN_GOOSE, find_rust_pen())
        check_adapter(tmp, run, PEN_GOOSE)
        check_edits(tmp, run, PEN_GOOSE)
        check_gameplay(tmp, PEN_GOOSE, run)
        check_packed(tmp, run, PEN_GOOSE)
        check_baked_meshlets(tmp, run, PEN_GOOSE)
        check_packing(tmp, run, PEN_GOOSE)
        check_pipeline(PEN_GOOSE, tmp)

        # 9. glTF / GLB import
        glb_path = os.path.join(tmp, "tri.glb")
        glb_out = os.path.join(tmp, "glb-out")
        make_test_glb(glb_path)
        run([PEN_GOOSE, "gltf", glb_path, "--out", glb_out])
        imp = json.load(open(os.path.join(glb_out, "tri.import.json")))
        assert len(imp["meshes"]) == 1 and len(imp["materials"]) == 1
        mesh = json.load(open(os.path.join(glb_out, imp["meshes"][0]["mesh"])))
        assert len(mesh["positions"]) == 9 and mesh["indices"] == [0, 1, 2]
        assert imp["meshes"][0]["material"] == "tri_default.material.json"
        check_scene_import(tmp, glb_path, PEN_GOOSE, find_rust_pen())
        print("[PASS] gltf/glb import")

        # 10. Protocol codegen + --check
        gen_path = os.path.join(tmp, "protocol_gen.goose")
        schema_path = os.path.join(REPO_ROOT, "protocol", "schema.json")
        checked_in = os.path.join(PEN_GOOSE_DIR, "src", "packets.goose")
        run([PEN_GOOSE, "codegen", "--out", checked_in, "--check"])
        with open(schema_path) as f:
            schema = json.load(f)
        # A wider matrix must move later header fields and change the total.
        schema["render"]["header"]["view"] = {"kind": "lanes", "count": 20}
        changed = os.path.join(tmp, "changed.json")
        with open(changed, "w") as f:
            json.dump(schema, f)
        run([PEN_GOOSE, "codegen", "--schema", changed, "--out", gen_path])
        with open(gen_path) as f:
            generated = f.read()
        assert "HDR_PROJECTION: i64 = 40;" in generated
        assert "PACKET_HEADER_FLOATS: i64 = 270;" in generated
        assert run([PEN_GOOSE, "codegen", "--schema", changed, "--out", checked_in, "--check"], check=False).returncode
        run([PEN_GOOSE, "codegen", "--schema", schema_path, "--out", gen_path])
        run([PEN_GOOSE, "codegen", "--schema", schema_path, "--out", gen_path, "--check"])
        with open(gen_path, "a") as f:
            f.write("// stale\n")
        stale = run([PEN_GOOSE, "codegen", "--schema", schema_path, "--out", gen_path, "--check"], check=False)
        assert stale.returncode != 0
        print("[PASS] codegen & freshness check")

        check_traps(PEN_GOOSE, tmp)
        mapped = check_guest_symbols(PEN_GOOSE, tmp)

        # 11. Guest unit test runner (squid:tests)
        twasm = os.path.join(tmp, "tests.wasm")
        make_squid_tests_wasm(twasm)
        rtg = run([PEN_GOOSE, "test-guest", twasm])
        assert "2 passed, 0 failed" in rtg.stdout
        print("[PASS] test-guest (squid:tests Check + Trap)")

        # Four independently named modules. A failure in the middle must
        # neither hide later results nor let another module supply its code.
        workers = [()]
        if Path(PEN_GOOSE).resolve().with_name("test-aot").is_file():
            workers.append(("--aot",))
        modules = []
        for i in range(4):
            path = Path(tmp) / f"worker {i}.wasm"
            make_squid_tests_wasm(path, fail=i == 1, export=f"test_{i}", label=f"check test_{i}")
            modules.append(path)
        for mode in workers:
            result = run([PEN_GOOSE, "test-guest", *mode, "--jobs", "2", *modules], check=False)
            assert result.returncode == 1 and "7 passed, 1 failed" in result.stderr, result
            positions = [result.stderr.index(f"test_{i}") for i in range(4)]
            assert positions == sorted(positions) and "FAIL" in result.stderr, result
        print("[PASS] isolated test modules, ordered results and failure propagation")

        # Retain a checkpoint at least 30 seconds back at the actual
        # game rate. Keep absolute report positions across input rotation.
        for rate, start in [("2", 90), ("3.5", 30)]:
            slow = Path(tmp) / "slow.penbug"
            live = run([PEN_GOOSE, "run", bundle_dir, "--fps", rate, "--history", "--script",
                        f"wait=158 pause report={slow} rewind=150 resume wait=4"])
            assert f"history starts at frame {start}" in live.stderr
            assert "frames=163 " in live.stdout
            with tarfile.open(slow, "r:") as archive:
                assert b"at frame 158" in archive.extractfile("report.txt").read()
            replay = run([PEN_GOOSE, "run", bundle_dir, "--replay", slow])
            assert f"frames={158-start} " in replay.stdout
        print("[PASS] elapsed history limits, report positions and standalone suffix replay")

        # A report captures state before its tick, including steps while paused.
        report = Path(tmp) / "reports" / "test.penbug"
        saved = Path(tmp) / "before.save"
        run([PEN_GOOSE, "run", bundle_dir, "--script",
             f"wait=5 pause step=3 wait=4 step save={saved} report={report}"])
        unpacked = Path(tmp) / "unpacked"
        result = run([PEN_GOOSE, "report", str(report), "--out", str(unpacked)])
        assert "its recording: 9 frames" in result.stdout
        assert (unpacked / "state.bin").read_bytes() == saved.read_bytes()
        with tarfile.open(report, "r:") as archive:
            assert archive.getnames() == ["report.txt", "log.txt", "recording.penrec", "state.bin"]
            assert archive.extractfile("recording.penrec").read() == (unpacked / "recording.penrec").read_bytes()
        replay = run([PEN_GOOSE, "run", bundle_dir, "--replay", str(report)])
        assert "frames=9 " in replay.stdout
        assert next(x for x in replay.stdout.split() if x.startswith("fnv1a=")) in (unpacked / "log.txt").read_text()
        if find_rust_pen():
            assert "9 frames" in run([find_rust_pen(), "report", str(report)]).stdout
        damaged = bytearray(report.read_bytes())
        damaged[124] ^= 1
        report.write_bytes(damaged)
        assert run([PEN_GOOSE, "report", str(report)], check=False).returncode
        assert run([PEN_GOOSE, "run", bundle_dir, "--replay", str(report)], check=False).returncode
        print("[PASS] paused stepping, ustar report, snapshot extraction and embedded replay")

        # 12. Packets + optional bit-exact parity against Rust pen (including native.snapshot)
        gp_dir = os.path.join(tmp, "packets-goose")
        run([PEN_GOOSE, "packets", gp_dir, "--game", bundle_dir, "--frames", "20"])
        assert os.path.isfile(os.path.join(gp_dir, "schema.txt"))
        assert os.path.isfile(os.path.join(gp_dir, "native.snapshot"))
        assert len(glob.glob(os.path.join(gp_dir, "output", "*.f32"))) == 20

        if "--sessions" in sys.argv:
            check_simd(PEN_GOOSE, tmp)
            subprocess.run(
                ["node", Path(__file__).with_name("test_sessions.mjs"), game_wasm, gp_dir, "", mapped], check=True
            )

        rust_pen = find_rust_pen()
        if rust_pen:
            rp_dir = os.path.join(tmp, "packets-rust")
            rp = run([rust_pen, "packets", rp_dir, "--game", bundle_dir, "--frames", "20"], check=False)
            if rp.returncode == 0:
                for sub in ("input", "output"):
                    for i in range(20):
                        f_g = os.path.join(gp_dir, sub, f"{i:05d}.f32")
                        f_r = os.path.join(rp_dir, sub, f"{i:05d}.f32")
                        assert sha256_file(f_g) == sha256_file(f_r), f"parity mismatch at {sub}/{i:05d}.f32"
                assert sha256_file(os.path.join(gp_dir, "native.snapshot")) == sha256_file(
                    os.path.join(rp_dir, "native.snapshot")
                ), "native.snapshot parity mismatch"
                print(f"[PASS] bit-exact 20/20 packet + snapshot parity vs Rust pen ({rust_pen})")

        # Rust Pen 35a95eee at 1280x720. Keep the input oracle available without Rust Pen.
        mixed = (
            "key=F2 wait=2 key=PageDown key=KeyA down=Digit1 up=Digit1 type=hé🐙 "
            "click=21,51 move=83,83 drag=75,12,212,87 glide=10,14,7 wheel=-1.25,4,98 "
            "key=Space key=Backquote motion=1.5,-4 compose=猫狗,1 commit=🐈 tune=demo=0.25 key=é"
        )
        devices = (
            "pad=connect pad=south pad=left_trigger,0.499 pad=left_trigger,0.501 "
            "pad=left_trigger,0.505 pad=left_x,0.10 pad=left_y,0.82 pad=right_y,-1 "
            "pad=right_x,0.25 pad=disconnect pad=disconnect pad=east pad=disconnect "
            "touch=77,21,32 touch=77,21,32 touch=77,30,40 touch=54,78,40 touch=77,31,40 "
            "touch=54,95,64 touch=77,28,30 touch=22,60,78 touch=54,120,56 lift=54 "
            "touch=18,23,42 lift=22 lift=18 touch=77,0,0 lift=77 lift=43 touch=55,23,20 lift=55"
        )
        for name, script, expected in (
            ("mixed", mixed, "0bf62c5bc27f24a228c74f55a07d692dcd661f5f22ac7cd3228b876b3febaae1"),
            ("devices", devices, "8b8e2c296fc513142e1382daf3308b768357275e73aa59fe8c68bfdf9a5d7dab"),
        ):
            dump = os.path.join(tmp, name)
            run([PEN_GOOSE, "packets", dump, "--game", bundle_dir, "--frames", "40", "--script", script])
            digest = hashlib.sha256()
            for i in range(40):
                with open(os.path.join(dump, "input", f"{i:05d}.f32"), "rb") as packet:
                    digest.update(packet.read())
            assert digest.hexdigest() == expected, name
        args = ["packets", os.path.join(tmp, "invalid"), "--game", bundle_dir]
        assert "frames=2 " in run([PEN_GOOSE, "run", bundle_dir, "--script", "key=F2"]).stdout
        for bad in (
            ["--script", "key=F2 bad=step"], ["--script-file", os.path.join(tmp, "missing")],
            ["--script", "pad=left_trigger,-1"], ["--script", "pad=left_x"], ["--script", "touch=1,2"],
            ["--record", "x"],
        ):
            assert run([PEN_GOOSE, *args, *bad], check=False).returncode != 0
        print("[PASS] 80 scripted inputs match Rust, including Unicode, pointer, touch and gamepad events")

        check_reports(PEN_GOOSE, tmp)
        check_services(PEN_GOOSE, tmp)
        check_worker_slots(PEN_GOOSE, tmp)
        check_tail_exchange(PEN_GOOSE, tmp)
        check_worker_package(PEN_GOOSE, tmp)
        check_retained(PEN_GOOSE, tmp)
        check_plain_abi(PEN_GOOSE, tmp)
        check_game_aot(PEN_GOOSE, bundle_dir, tmp)
        check_checkout_tool(PEN_GOOSE, tmp)
        check_plugins(PEN_GOOSE, tmp)
        check_compiler(PEN_GOOSE, tmp, game_wasm)
        check_scenarios(PEN_GOOSE, tmp)
        check_dev(PEN_GOOSE, tmp)
        check_recovery(PEN_GOOSE, tmp)
        check_deadline(PEN_GOOSE, tmp)
        check_live(PEN_GOOSE, tmp)
        check_player(tmp, bundle_dir)
        check_optimization(PEN_GOOSE, tmp)

        # 13. Host services & kernel metadata inspection
        gdev_wasm = os.path.join(os.path.dirname(REPO_ROOT), "gdev", ".pen", "runtime", "game.wasm")
        if not os.path.isfile(gdev_wasm):
            gdev_wasm = os.path.expanduser("~/src/gdev/.pen/runtime/game.wasm")
        if os.path.isfile(gdev_wasm):
            ri_g = run([PEN_GOOSE, "inspect", gdev_wasm])
            assert "kernels: 1" in ri_g.stdout and "plan_routes" in ri_g.stdout
            gdev_dir = os.path.dirname(os.path.dirname(os.path.dirname(gdev_wasm)))
            gdev_rec = os.path.join(tmp, "gdev.penrec")
            r_live = run([PEN_GOOSE, "run", gdev_dir, "--frames", "5", "--record-input", gdev_rec])
            r_rep = run([PEN_GOOSE, "run", gdev_dir, "--replay", gdev_rec])
            fnv_live = [t for t in r_live.stdout.split() if t.startswith("fnv1a=")][0]
            fnv_rep = [t for t in r_rep.stdout.split() if t.startswith("fnv1a=")][0]
            assert fnv_live == fnv_rep, f"gdev live/replay fnv1a mismatch: {fnv_live} != {fnv_rep}"
            print(f"[PASS] gdev #kernel inspect + live/replay parity ({fnv_live})")

    print("ALL pen-goose TESTS PASSED")


if __name__ == "__main__":
    main()
