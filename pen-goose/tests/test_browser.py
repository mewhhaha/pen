"""WebGL and WebGPU presentation, live keyboard input and Web Audio."""
import gzip
import hashlib
import json
import math
import os
import re
import select
import shutil
import socket
from pathlib import Path
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import wave
import zipfile

from edits import editor
from images import recipe
from video import video_game
from audio import audio_blocks, bus_frames, check_opus_streams
from instances import instance_fixture
from occlusion import deferred_fixture, occlusion_fixture
from mesh_filters import mesh_filter_fixture
from cameras import camera_frames
from mesh import material_views_fixture, cluster_fixture, detail_fixture, swarm_fixture, radiance_fixture, world_fixture, shape_fixture, outline_fixture, line_fixture, diffusion_fixture, ray_fixture, moving_shadow, grid_fixture, particle_fixture, solid_fixture, reflection_fixture, animation_fixture, motion_fixture, decal_fixture, oit_fixture, frame, make_frames, large_mesh_textures, prepare_mesh
from accessibility import controls
from traps import trap_game
from guest_symbols import mapped_guest
from services import frame_header, ONCE, kernel_context, make_guest
from web_dev import check_web_dev
from test_pen_goose import ensure_rust_guest_bundle, PEN_GOOSE


def exercise_site(site, expected, mode, *args):
    command = ["node", Path(__file__).with_name("browser.mjs"), site, expected, mode, *args]
    subprocess.run(command, check=True)
    if mode in ("replay", "spectate", "kernels", "mix", "stream", "video", "webgpu", "cameras", "saves", "trap", "restore", "access"):
        subprocess.run(command, check=True, env=dict(os.environ, PEN_WEB_WITHOUT="jspi"))


def check_page_saves(tmp, pen):
    """The snapshot is larger than Chromium's localStorage quota."""
    from services import packet

    game = tmp / "page-saves"
    site = tmp / "saves-site"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    # Increment the saved counter every frame. Write one quicksave just
    # after startup, leaving autosave and the other page's state distinct.
    frame = [2, *frame_header()]
    module = f"""(module
      (import "pen:guest/1" "exchange" (func $exchange (param i32) (result i32)))
      ;; Exercise both plain ABI arena aliases and repeated imports during restore.
      (import "pen:guest/1" "exchange" (func $resume (param i32) (result i32)))
      (memory (export "squid:memory") 256)
      (func (export "squid:allocate") (param i32) (result i32) i32.const 8388608)
      (data (i32.const 4) "{packet([4670544, 2, 1, 0])}")
      (data (i32.const 32) "{packet([1])}")
      (data (i32.const 64) "{packet([4])}")
      (data (i32.const 128) "{packet(frame)}")
      (func (export "pen:main")
        (local $reply i32) (local $op f32) (local $request i32) (local $calls i32)
        (i32.store (i32.const 4096) (i32.const 1572865))
        (f32.store (i32.const 4100) (f32.const 3))
        (f32.store (i32.const 6295556) (f32.const 23))
        (local.set $reply (i32.const 4))
        (loop $next
          (local.set $request (call $resume (local.get $reply)))
          (local.set $op (f32.load offset=8 (local.get $request)))
          (if (f32.eq (local.get $op) (f32.const 0)) (then return))
          (local.set $reply (i32.const 32))
          (if (f32.eq (local.get $op) (f32.const 2)) (then
            (local.set $calls (i32.add (local.get $calls) (i32.const 1)))
            (f32.store (i32.const 4104) (f32.add (f32.load (i32.const 4104)) (f32.const 1)))
            (f32.store (i32.const {128 + 4*(2+12)}) (f32.convert_i32_u (i32.eq (local.get $calls) (i32.const 2))))
            (local.set $reply (i32.const 128))))
          (if (f32.eq (local.get $op) (f32.const 3)) (then
            (local.set $reply (i32.const 4096))))
          (if (f32.eq (local.get $op) (f32.const 4)) (then
            (f32.store (i32.const 4104) (f32.load offset=12 (local.get $request)))
            (local.set $reply (i32.const 64))))
          br $next)))"""
    subprocess.run(["wat2wasm", "-", "-o", game / "game.wasm"], input=module, text=True, check=True)
    subprocess.run([pen, "build", "--web", "--game", game, "--out", site], check=True)
    exercise_site(site, "-", "saves")


def check_browser_spectate(tmp, game):
    from base64 import b64encode
    from hashlib import sha1

    site = tmp / "spectate-site"
    subprocess.run([PEN_GOOSE, "build", "--web", "--web-compact", "--game", game, "--out", site], check=True)
    rec = tmp / "spectate.penrec"
    shot = tmp / "spectate.png"
    live = subprocess.run([PEN_GOOSE, "run", game, "--headless", "--size", "320x240", "--fps", "60",
                           "--script", "wait=2 down=ArrowRight wait=4", "--record-input", rec, "--shot", shot],
                          text=True, capture_output=True, check=True)
    expected_hash = re.search(r"fnv1a=([0-9a-f]+)", live.stdout).group(1)
    recorded = rec.read_bytes()
    at = 20 + 4 * struct.unpack_from("<I", recorded, 16)[0]
    assert recorded[at:at+8] == bytes(8)
    at += 8
    moment = b"PNET\x01\x03" + recorded[12:at]
    frames = []
    while at < len(recorded):
        end = at + 4 + 4 * struct.unpack_from("<I", recorded, at)[0]
        assert recorded[end:end+8] == bytes(8)
        frames.append(recorded[at:end] + bytes(5))
        at = end + 8
    assert at == len(recorded) and len(frames) >= 6
    start = b"PSTR\x01\x01" + struct.pack("<Q", 30) + moment
    first_half = b"PSTR\x01\x02" + struct.pack("<QI", 30, 3) + b"".join(frames[:3])
    full_batch = b"PSTR\x01\x02" + struct.pack("<QI", 30, len(frames)) + b"".join(frames)
    end_msg = b"PSTR\x01\x03"
    # Send initial Start + 3 frames, then rewind Start(30) + all frames + End.
    packets = [start, first_half, start, full_batch, end_msg]
    target_frame = str(30 + len(frames))

    def send_ws(peer, payload):
        n = len(payload)
        if n < 126:
            head = bytes([0x82, n])
        elif n < 65536:
            head = bytes([0x82, 126]) + struct.pack(">H", n)
        else:
            head = bytes([0x82, 127]) + struct.pack(">Q", n)
        peer.sendall(head + payload)

    def serve_two(sock):
        for _ in range(2):
            peer, _ = sock.accept()
            with peer:
                peer.settimeout(10)
                hdr = bytearray()
                while not hdr.endswith(b"\r\n\r\n"):
                    chunk = peer.recv(4096)
                    assert chunk and len(hdr) < 16384
                    hdr.extend(chunk)
                key = re.search(rb"Sec-WebSocket-Key:\s*([^\r\n]+)", hdr, re.I).group(1)
                accept = b64encode(sha1(key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest())
                peer.sendall(b"HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n"
                             b"Upgrade: websocket\r\nSec-WebSocket-Accept: " + accept + b"\r\n\r\n")
                for pkt in packets:
                    send_ws(peer, pkt)
                # Keep socket open briefly so Chromium reads all frames before close.
                try:
                    peer.recv(64)
                except OSError:
                    pass

    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        sock.listen(4)
        sock.settimeout(30)
        url = f"ws://127.0.0.1:{sock.getsockname()[1]}/stream"
        t = threading.Thread(target=serve_two, args=(sock,), daemon=True)
        t.start()
        exercise_site(site, shot, "spectate", url, target_frame, expected_hash)
        t.join(timeout=10)

    # Also verify a live browser viewer connecting directly to native `pen desktop --broadcast`.
    if Path(PEN_GOOSE).with_name("pen-socket").exists() and Path(PEN_GOOSE).with_name("pen-window").exists():
        live_shot = tmp / "live-broadcast.png"
        env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_AUDIODRIVER="dummy", SDL_RENDER_DRIVER="software")
        with subprocess.Popen(
            [PEN_GOOSE, "desktop", game, "--size", "320x240", "--fps", "30", "--frames", "90",
             "--mute", "--broadcast", "127.0.0.1:0", "--shot", live_shot],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        ) as host:
            try:
                assert select.select([host.stderr], [], [], 15)[0]
                line = host.stderr.readline().strip()
                assert "streaming to viewers on ws://" in line, line
                ws_url = "ws://" + line.split("ws://", 1)[1]
                # Run browser.mjs (JSPI) directly while host streams live for ~3 s.
                viewer = subprocess.Popen(
                    ["node", Path(__file__).with_name("browser.mjs"), site, live_shot, "spectate", ws_url, "90"],
                )
                assert host.wait(timeout=20) == 0, host.stderr.read()
                assert viewer.wait(timeout=20) == 0
                print("[PASS] browser spectate joined live native --broadcast and matched final frame")
            finally:
                if host.poll() is None:
                    host.terminate()


def check_linked_replay(tmp, game):
    site = tmp / "replay-site"
    expected = tmp / "replay.png"
    subprocess.run([PEN_GOOSE, "build", "--web", "--game", game, "--out", site], check=True)
    native = subprocess.run([PEN_GOOSE, "run", game, "--size", "320x240", "--fps", "30",
                    "--script", "wait=3 down=ArrowRight wait=17", "--frames", "21",
                    "--record-input", site / "movie.penrec", "--shot", expected],
                    check=True, stdout=subprocess.PIPE, text=True)
    packet = re.search(r"fnv1a=([0-9a-f]{16})", native.stdout)[1]
    exercise_site(site, expected, "replay", packet)


def web_test_environment(without, **paths):
    env = dict(os.environ, PEN_WEB_WITHOUT=without, **paths)
    env.setdefault("PEN_WEB_GPU", "software")
    return env


def check_embedding(tmp, game):
    assets = game / "assets"
    (assets / "parts").mkdir()
    (assets / "mesh.wgsl").rename(assets / "parts/body.wgsl")
    (assets / "mesh.wgsl").write_text('#include "parts/body.wgsl"\n')
    for without in ("", "jspi"):
        subprocess.run(["node", Path(__file__).with_name("embed.mjs"), tmp / "webgpu", game, tmp / "webgpu.png"],
                       check=True, env=web_test_environment(without))


def check_conformance(tmp, game, site):
    packets = tmp / "conformance"
    tests = Path(__file__).resolve().parents[2] / "crates/pen-web/tests"
    subprocess.run([PEN_GOOSE, "packets", packets, "--game", game,
                    "--script", "wait=3 down=ArrowRight wait=12 up=ArrowRight wait=6"], check=True)
    subprocess.run(["node", tests / "services.mjs", site], check=True)
    with tarfile.open(site / "game.tar") as archive:
        assert "game/game.wasm" not in archive.getnames()
    for without in ("", "jspi"):
        subprocess.run(["node", Path(__file__).with_name("conformance.mjs"), site],
                       env=web_test_environment(without, PEN_PACKETS=str(packets)), check=True)
    print("[PASS] exported API matched native packets, snapshot and service digest with and without JSPI")


def check_export(site, archive):
    names = sorted(f.name for f in site.iterdir())
    template = Path(__file__).parents[2] / "crates/pen-web/service-worker.js"
    worker = (site / "service-worker.js").read_text()
    manifest = json.loads(worker.split("const EXPORT = ")[1].split(";")[0])
    digest = hashlib.sha256(template.read_bytes())
    with zipfile.ZipFile(archive) as z:
        assert sorted(z.namelist()) == names
        for name in names:
            data = (site / name).read_bytes()
            assert z.read(name) == data
            if name.endswith((".br", ".gz")):
                base, encoding = name.rsplit(".", 1)
                assert encoding in manifest["files"][base]
                original = site / base
                assert len(data) * 10 <= original.stat().st_size * 9
                assert z.getinfo(name).compress_type == zipfile.ZIP_STORED
                if encoding == "gz":
                    assert gzip.decompress(data) == original.read_bytes()
            elif name != "service-worker.js":
                digest.update(name.encode() + b"\0" + struct.pack("<Q", len(data)) + data)
        assert z.getinfo("player.wasm").compress_type == zipfile.ZIP_DEFLATED
    assert manifest["version"] == digest.hexdigest()[:16]
    packed = {f"{base}.{ext}" for base, encodings in manifest["files"].items() for ext in encodings}
    assert sorted(manifest["files"]) == sorted(set(names) - packed - {"service-worker.js"})
    assert manifest["files"]["player.wasm"] == ["br", "gz"]
    subprocess.run(["node", "-e", """
        const fs = require('node:fs'), zlib = require('node:zlib');
        for (const name of fs.readdirSync('.').filter(n => n.endsWith('.br'))) {
          const raw = zlib.brotliDecompressSync(fs.readFileSync(name));
          if (!raw.equals(fs.readFileSync(name.slice(0, -3)))) throw new Error(name);
        }
    """], cwd=site, check=True)


def check_browser_kernels(tmp):
    # The guest changes its clear color only when it receives the last
    # two data events of the three-worker context reply (42, 51, 64).
    tick = ONCE + """
    (local.set $seen (i32.const 32800))
    (block $done (loop $events
      (br_if $done (i32.ge_u (local.get $seen)
        (i32.add (i32.const 32800) (i32.mul (i32.const 20)
         (i32.trunc_f32_u (f32.load (i32.const 32792)))))))
      (if (i32.and
          (i32.and (f32.eq (f32.load (local.get $seen)) (f32.const 14))
                   (f32.eq (f32.load offset=4 (local.get $seen)) (f32.const 0)))
          (i32.and (f32.eq (f32.load offset=12 (local.get $seen)) (f32.const 42))
                   (f32.eq (f32.load offset=16 (local.get $seen)) (f32.const 51))))
        (then
          (if (f32.ne (f32.load offset=28 (local.get $seen)) (f32.const 64)) (then unreachable))
          (f32.store (i32.const 16600) (f32.const 1))))
      (local.set $seen (i32.add (local.get $seen) (i32.const 20)))
      (br $events)))
    """
    game, _, _ = kernel_context(tmp, tick)
    site = tmp / "kernels"
    expected = tmp / "kernel.png"
    subprocess.run([PEN_GOOSE, "build", "--web", "--web-compact", "--game", game, "--out", site], check=True)
    make_guest(game, [], clear=(1, 0, 0))
    subprocess.run([PEN_GOOSE, "run", game, "--size", "960x640", "--frames", "1",
                    "--shot", expected], check=True)
    exercise_site(site, expected, "kernels")


def check_browser_services(tmp):
    game = tmp / "page-devices"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    # Promise completions follow synchronous URL answers. Validate them in
    # guest memory so a successful device call alone cannot pass the test.
    chars = list(map(ord, "λ🙂語A"))
    link = list(map(ord, "https://example.invalid/東京"))
    requests = [(1, 2, 0, [0]*4, link), (2, 2, 0, [0]*4, link+[32]), (3, 2, 0, [0]*4, link+[97]),
                (4, 1, 0, [0]*4, chars), (5, 1, 1, [0]*4, []), (6, 1, 1, [0]*4, [])]
    rows = [(13, 0, 1, 1, 0), (13, 2, 2, 0, 0), (13, 1, 3, 0, 0), (13, 0, 4, 4, 0),
            (13, 0, 5, 0, 4), (14, 5, *chars[:3]), (14, 5, chars[3], 0, 0), (13, 1, 6, 0, 0)]
    check = []
    for i, row in enumerate(rows):
        for j, value in enumerate(row):
            addr = 32800 + 20*i + 4*j
            check.append(f"(if (f32.ne (f32.load (i32.const {addr})) (f32.const {value})) (then unreachable))")
    make_guest(game, requests, second_frame="\n".join(check))
    compare(tmp, game, "services", "wait=1")


def check_browser_gamepads(tmp):
    game = tmp / "controller-game"
    assets = game / "assets"
    assets.mkdir(parents=True)
    (assets / "catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    # Check the protocol lanes inside the real guest. The first draw
    # connects two devices and the second draw disconnects only slot 0.
    ticks = {
        3: [(15, 0, 1, 0, 0), (17, 0, 0, 1, 1), (18, 0, 0, 0.6, 0),
            (18, 1, 0, 0.8, 0), (15, 1, 0, 0, 0), (17, 2, 1, 0.5, 1)],
        4: [(17, 0, 0, 0, 0), (18, 0, 0, 0, 0), (18, 1, 0, 0, 0), (16, 0, 0, 0, 0)],
        5: [(15, 0, 1, 0, 0)],
        # First contact presses the pointer, a second releases it.
        6: [(23, 0, 120, 80, 0), (5, 0, 120, 80, 0), (3, 0, 120, 80, 0),
            (23, 1, 240, 80, 0), (4, 0, 120, 80, 0)],
        7: [(23, 1, 360, 80, 1), (24, 2, 60, 0, 0), (25, 0, 240, 80, 2)],
        8: [(23, 1, 372, 80, 2), (23, 0, 120, 80, 3)],
        9: [(23, 0, 120, 80, 0), (5, 0, 120, 80, 0), (3, 0, 120, 80, 0),
            (23, 0, 132, 80, 2), (4, 0, 132, 80, 0)],
        10: [(5, 0, 120, 80, 0), (3, 2, 120, 80, 0), (22, 0, -4, 3, 0),
             (5, 0, 112, 86, 0), (4, 2, 112, 86, 0), (6, 0, 112, 86, 3.5),
             (6, 0, 112, 86, -200), (6, 0, 112, 86, 640), (5, 0, 120, 80, 0)],
        11: [(21, 2, 1, 0, 0), (20, ord("😀"), 1, 0, 0), (20, ord("漢"), 1, 0, 0),
             (21, 0, 0, 0, 0), (20, ord("😁"), 0, 0, 0), (20, ord("字"), 0, 0, 0)],
        12: [(1, 233, 0, 0, 0), (20, 233, 0, 0, 0), (20, 233, 0, 0, 0), (2, 233, 0, 0, 0)],
        13: [(21, 1, 1, 0, 0), (20, ord("か"), 1, 0, 0)],
        14: [(21, 0, 0, 0, 0)],
    }
    # The asset prefetch pass has no hardware. Start checking when a
    # controller connects and require the subsequent disconnect/reuse.
    checks = ["""(if (i32.and (i32.eq (local.get $frames) (i32.const 3))
                   (f32.eq (f32.load (i32.const 32800)) (f32.const 15)))
                   (then (i32.store (i32.const 8192) (i32.const 1))))
                (if (i32.load (i32.const 8192)) (then"""]
    for frame_number, rows in ticks.items():
        checks.append(f"(if (i32.eq (local.get $frames) (i32.const {frame_number})) (then")
        for i, row in enumerate(rows):
            for j, value in enumerate(row):
                addr = 32800 + 20*i + 4*j
                checks.append(f"(if (f32.ne (f32.load (i32.const {addr})) (f32.const {value})) (then unreachable))")
        checks.append("))")
    checks.append("))")
    # Hidden boxes cannot take the input method, even if marked focused.
    hidden = [1, 0, 22, 8, 4, 10, 10, 1, 1, 0, 1, *([0] * 10), 1, 1, 0, 65]
    field = [2, 0, 22, 40, 20, 120, 30, 1, 1, *([0] * 15)]
    # Drop focus mid-composition. FRAME starts at 64 with a length, ack
    # and render header. The focused bit is lane 8 of the second node.
    focus = 64 + 4 * (2 + 266 + len(hidden) + 8)
    checks.append(f"(if (i32.eq (local.get $frames) (i32.const 13)) "
                  f"(then (f32.store (i32.const {focus}) (f32.const 0))))")
    make_guest(game, [], haptics=[(1, 1.5, 0.25, 0.001), (0, 0.5, -1, 0)],
               live_tick="\n".join(checks), ui=[hidden, field])
    compare(tmp, game, "gamepads", "wait=1")


def check_web_profiles(tmp):
    # Exercise a checkout through its own Wasm compiler. A bare source
    # program and no scene file make this eligible for automatic 2D.
    game = tmp / "profiles"
    subprocess.run([PEN_GOOSE, "new", game, "--plugin", "sample", "--entry", "src/input.bin"], check=True)
    subprocess.run(["wat2wasm", Path(__file__).with_name("compiler.wat"), "-o", game / "sample.wasm"],
                   check=True)
    config = game / "pen.json"
    manifest = json.loads(config.read_text())
    manifest["plugins"] = {"sample": {"wasm": "sample.wasm"}}
    src = game / "src"
    (src / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    empty = frame_header()
    make_frames(game, empty, empty)
    (src / "input.bin").write_bytes((game / "game.wasm").read_bytes())
    site = tmp / "tiers"
    cmd = [PEN_GOOSE, "build", "--project", game, "--web", "--out", site]
    host = Path(PEN_GOOSE).parent / "browser"

    def check(profile, *flags):
        config.write_text(json.dumps(manifest))
        epoch = 1764000000
        subprocess.run([*cmd, *flags], check=True, env={**os.environ, "SOURCE_DATE_EPOCH": str(epoch)})
        assert all(p.stat().st_mtime_ns == epoch * 10**9 for p in [site, *site.rglob("*")])
        assert sorted(f.name for f in site.glob("*.wasm")) == ["player.wasm"]
        assert (site / "player.wasm").read_bytes() == (host / f"player{profile}.wasm").read_bytes()
        with tarfile.open(site / "game.tar") as archive:
            assert ("webgpu" in archive.getnames()) == (profile != "_compact")
            assert {m.mtime for m in archive} == {epoch}

    check("_2d", "--web-compact", "--gpu")
    manifest["web"] = {"mode": "3d", "features": ["render-2d", "gamepad"]}
    check("_2d")
    check("", "--web-features", "render-2d, render-3d")
    check("", "--web-features", "render-2d, deferred-shaders")
    manifest["web"] = {"features": ["netplay", "file-saves", "replay"]}
    check("_compact")
    check("_compact", "--web-features", "")
    original = (site / "player.wasm").read_bytes()
    for entry, flags in (({"mode": "5d"}, []), ({"features": [3]}, []),
                         ({"mode": "2d"}, ["--web-features", "not-a-feature"])):
        config.write_text(json.dumps({**manifest, "web": entry}))
        result = subprocess.run([*cmd, *flags], capture_output=True)
        assert result.returncode and b"web" in result.stderr
        assert (site / "player.wasm").read_bytes() == original
    print("[PASS] browser profile detection, project features, CLI precedence and invalid settings")

    # A full installation and a separately installed compact player.
    # A missing host must leave the published site intact.
    manifest.pop("web")
    config.write_text(json.dumps(manifest))
    custom = tmp / "custom browser"
    small = tmp / "compact browser"
    shutil.copytree(host, custom)
    shutil.copytree(host, small, ignore=shutil.ignore_patterns("*.wasm"))
    shutil.copyfile(host / "player_compact.wasm", small / "player.wasm")
    env = {**os.environ, "PEN_WEB_HOST": str(custom), "PEN_WEB_COMPACT_HOST": str(small)}
    for directory, flags in ((custom, []), (small, ["--web-compact"])):
        mark = f"<!-- {directory.name} -->"
        with (directory / "index.html").open("a") as page:
            page.write(mark)
        subprocess.run([*cmd, *flags], check=True, env=env)
        assert mark in (site / "index.html").read_text()
        assert (site / "player.wasm").read_bytes() == (directory / "player.wasm").read_bytes()
    worker = (site / "service-worker.js").read_bytes()
    (custom / "index.html").unlink()
    invalid = subprocess.run(cmd, env=env, capture_output=True)
    assert invalid.returncode and b"PEN_WEB_HOST" in invalid.stderr
    assert (site / "service-worker.js").read_bytes() == worker
    print("[PASS] web host overrides and retained export on incomplete host")


def check_browser_trap(tmp):
    game = tmp / "trap-game"
    trap_game(game)
    site = tmp / "trap"
    subprocess.run([PEN_GOOSE, "build", "--web", "--game", game, "--out", site], check=True)
    exercise_site(site, "-", "trap")
    mapped = tmp / "mapped-trap"
    _, frames = mapped_guest(mapped)
    site = tmp / "mapped-trap-site"
    subprocess.run([PEN_GOOSE, "build", "--web", "--no-optimize", "--game", mapped, "--out", site], check=True)
    exercise_site(site, json.dumps(frames), "trap")
    # First publish a valid frame, then invalidate one header lane.
    make_guest(game, [], second_frame="(f32.store (i32.const 280) (f32.const nan))")
    site = tmp / "rejection"
    subprocess.run([PEN_GOOSE, "build", "--web", "--game", game, "--out", site], check=True)
    exercise_site(site, "-", "rejection")
    # The original game asks for Continue once. Only the restored
    # instance starts with a non-startup packet on its first call.
    make_guest(game, [], flags=[13], live_tick="""
        (if (i32.and (i32.eq (local.get $frames) (i32.const 1))
                     (i32.eq (local.get $reply) (i32.const 64))) (then
            (f32.store (i32.const 280) (f32.const nan))))
    """, second_frame="(f32.store (i32.const 124) (f32.const 0))")
    site = tmp / "restore"
    subprocess.run([PEN_GOOSE, "build", "--web", "--game", game, "--out", site], check=True)
    exercise_site(site, "-", "restore")


def check_browser_access(tmp):
    game = tmp / "interface"
    controls(game, dismiss=True)
    compare(tmp, game, "access", "wait=2")


def compare(tmp, game, mode, script, *, settle=True):
    site = tmp / mode
    expected = tmp / f"{mode}.png"
    gpu = ["--gpu"] if mode in ("undo", "video", "webgpu", "cameras", "material-views", "color", "decals", "weighted", "temporal", "reflections", "solids", "particles", "indirect", "rays", "reservoirs", "diffusion", "lines", "shapes", "world", "feedback", "batches", "uncover", "retest", "reverse", "cluster", "detail", "swarm", "radiance", "outline", "animation") else []
    compact = mode in ("keyboard", "stream", "locale")
    profile = ["--web-compact"] if compact else gpu
    if mode == "webgpu":
        profile = []  # The opening mesh draws select WebGPU even without --gpu.
    if mode in ("shapes", "world"):
        profile = ["--web-features", "web-2d"]
    if mode == "video":
        profile = ["--web-features", "video"]
    archive = tmp / "game.zip"
    package = ["--zip", archive] if mode == "keyboard" else []
    subprocess.run([PEN_GOOSE, "build", "--web", *profile, "--game", game, "--out", site, *package], check=True)
    if package:
        check_export(site, archive)
    if mode == "webgpu":
        original = (site / "player.wasm").read_bytes()
        result = subprocess.run([PEN_GOOSE, "build", "--web", "--web-features", "web-2d",
                                 "--game", game, "--out", site], capture_output=True)
        assert result.returncode and b"web-3d" in result.stderr, result.stderr
        assert (site / "player.wasm").read_bytes() == original
    expected_modules = ["player.wasm"]
    if not compact and mode not in ("shapes", "world", "video"):
        expected_modules = ["game.wasm", "pen_web_bg.wasm", "player.wasm"]
    assert sorted(f.name for f in site.glob("*.wasm")) == expected_modules
    if mode in ("shapes", "world"):
        host = Path(PEN_GOOSE).parent / "browser"
        assert (site / "player.wasm").read_bytes() == (host / "player_2d.wasm").read_bytes()
        assert (site / "player.wasm").stat().st_size < (host / "player.wasm").stat().st_size
    if compact:
        full = Path(PEN_GOOSE).parent / "browser/player.wasm"
        assert (site / "player.wasm").stat().st_size < full.stat().st_size
    with tarfile.open(site / "game.tar") as archive:
        saved = archive.extractfile("game/assets/saved.json")
        assert saved and json.load(saved) == {"format": "ink-persist-v1" if mode == "audio" else "opaque"}
    env = dict(os.environ, PEN_LOCALE="pt-BR") if mode == "locale" else None
    startup = [] if settle else ["--no-settle"]
    subprocess.run([PEN_GOOSE, "run", game, *gpu, *startup, "--data", tmp / f"data-{mode}", "--script", script,
                    "--size", "960x640", "--shot", expected], check=True, env=env)
    if mode in ("mix", "audio"):
        raw = b"".join(struct.pack("<1600f", *chunk) for chunk in audio_blocks(game, 3))
        expected.with_suffix(".f32").write_bytes(raw)
        # One accepted picture, then let the audio thread run for three blocks.
        solo = next(audio_blocks(game, 1, sizes=[2400]))
        expected.with_suffix(".solo.f32").write_bytes(struct.pack("<4800f", *solo))
    exercise_site(site, expected, mode)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/var/tmp") as tmp:
        tmp = Path(tmp)
        if "--replay-only" in sys.argv:
            example, _ = ensure_rust_guest_bundle(tmp)
            check_linked_replay(tmp, example)
            sys.exit(0)
        if Path(PEN_GOOSE).with_name("pen-socket").exists():
            check_web_dev(PEN_GOOSE, tmp, "--gpu" in sys.argv)
        example, _ = ensure_rust_guest_bundle(tmp)
        check_linked_replay(tmp, example)
        check_conformance(tmp, example, tmp / "replay-site")
        if "--gpu" in sys.argv:
            tests = Path(__file__).resolve().parents[2] / "crates/pen-web/tests"
            host = Path(PEN_GOOSE).parent / "browser"
            for without in ("", "jspi"):
                subprocess.run(["node", tests / "render_expansion.mjs"], check=True,
                               env=web_test_environment(without, PEN_WEB_HOST=str(host)))
        check_browser_spectate(tmp, example)
        check_page_saves(tmp, PEN_GOOSE)
        compare(tmp, example, "keyboard", "wait=1 down=ArrowRight wait=3")
        check_browser_services(tmp)
        check_browser_kernels(tmp)
        check_browser_gamepads(tmp)
        check_browser_access(tmp)
        check_browser_trap(tmp)
        game = tmp / "sound"
        assets = game / "assets"
        assets.mkdir(parents=True)
        (assets / "catalog.json").write_text('{"meshes":[],"materials":[],"sounds":["bell.wav"]}')
        with wave.open(str(assets / "bell.wav"), "wb") as stream:
            stream.setparams((1, 2, 22050, 0, "NONE", "PCM"))
            samples = [int(5000 * math.sin(i * 2 * math.pi * 440 / 22050)) for i in range(2205)]
            stream.writeframes(struct.pack("<2205h", *samples))
        make_guest(game, [], preferences=(0.5,), sounds=[(0, 0, 0.5, 0, 1, 24000, 0)])
        saved = assets / "saved.json"
        saved.write_text('{"format":"ink-persist-v1"}')
        compare(tmp, game, "audio", "wait=1")
        saved.unlink()

        make_frames(game, *bus_frames())
        compare(tmp, game, "mix", "wait=3")

        opus, pcm = check_opus_streams(tmp)
        (tmp / "stream.f32").write_bytes(pcm[:3*6400])
        compare(tmp, opus, "stream", "wait=3")

        # Require the second frame to receive the translation as service data.
        # The base and fallback both differ from the regional translation.
        (game / "text.json").write_text('{"label":"A"}')
        (game / "locales").mkdir()
        (game / "locales/pt.json").write_text('{"label":"B"}')
        # An isolate inside a directional override must keep the original
        # logical string for speech after the reordered glyphs.
        label = "Ç \u202ea\u202ab\u202c\u2066c\u2069\u202ad\u202ce\u202c"
        (game / "locales/pt-BR.json").write_text(json.dumps({"label": label}))
        checks = ["(if (f32.ne (f32.load (i32.const 32820)) (f32.const 14)) (then unreachable))"]
        for i, cp in enumerate(map(ord, "Ç edcba\0" + label)):
            addr = 32828 + 20*(i//3) + 4*(i%3)
            checks.append(f"(if (f32.ne (f32.load (i32.const {addr})) (f32.const {cp})) (then unreachable))")
        make_guest(game, [(1, 12, 0, [0]*4, list(map(ord, "label")))], second_frame="\n".join(checks))
        compare(tmp, game, "locale", "wait=2")

        if "--gpu" in sys.argv:
            check_web_profiles(tmp)
            color = tmp / "accessibility"
            (color / "assets").mkdir(parents=True)
            (color / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
            make_guest(color, [(1, 11, 0, [0, 4, 0, 0], [])], clear=(0.8, 0.1, 0.2))
            compare(tmp, color, "color", "wait=1")
            scene = tmp / "scene"
            editor(scene, [(32, "mark"), (240, "mark"), (None, "undo")])
            compare(tmp, scene, "undo", "move=12,23 move=1,3 move=5,9 wait=3")
            mesh = tmp / "mesh"
            prepare_mesh(mesh)
            large_mesh_textures(mesh)
            # A full-size RGBA float64 temporary used to exceed one
            # browser memory region before the first mesh could draw.
            material = mesh / "assets/mesh.material.json"
            material.write_text(material.read_text().replace("rough.png", "rough.gtex"))
            graph = [dict(op="source"), dict(op="luma", input=0, weights=[.3, .6, .1]),
                     dict(op="join", a=0, b=1),
                     dict(op="scale", input=2, scale=[0]*4, offset=[30/255, 181/255, 50/255, 1], clamp=True)]
            (mesh / "assets/rough.gtex").write_bytes(recipe(graph, width=1024, height=1024))
            # Startup submits a histogram pass with no readback. The
            # zero-time game frames retain those stops on both devices.
            startup = frame_header()
            a, b = frame(False), frame(True)
            for view in (startup, a, b):
                view[67] = 4
                view[181:195] = [1, 0, -6, 0, 3, 1, 0.1, 0.9, 0, -10, 6, 0.18, 0, 0]
            # Neither material occurs in a guest frame. Only the requested
            # shader and its inset variant should be compiled during play.
            catalog_path = mesh / "assets/catalog.json"
            catalog = json.loads(catalog_path.read_text())
            # The worker must preserve the literal asset path when caching
            # and fetching it. A second catalog entry should stay on disk.
            assets = mesh / "assets"
            (assets / "models").mkdir()
            catalog["meshes"] = ["models/quad #1%25?.mesh.json", "unseen.mesh.json"]
            (assets / "unseen.mesh.json").write_bytes((assets / "quad.mesh.json").read_bytes())
            (assets / "quad.mesh.json").rename(assets / catalog["meshes"][0])
            for key in ("warm", "cold"):
                name = key + ".material.json"
                catalog["materials"].append(name)
                (mesh / "assets" / name).write_text(json.dumps({
                    "shader": key + ".wgsl", "color": [1, 1, 1, 1], "lighting": "lit",
                }))
                (mesh / "assets" / (key + ".wgsl")).write_text(
                    "const " + key + "_marker = 1u;\n" + (mesh / "assets/mesh.wgsl").read_text())
            catalog_path.write_text(json.dumps(catalog))
            make_frames(mesh, a, b, startup=startup)
            compare(tmp, mesh, "webgpu", "wait=2")
            check_embedding(tmp, mesh)
            camera_frames(tmp / "multi-camera")
            compare(tmp, tmp / "multi-camera", "cameras", "wait=3")
            material_views_fixture(tmp / "shared-images")
            compare(tmp, tmp / "shared-images", "material-views", "wait=1")
            compare(tmp, video_game(tmp), "video", "wait=2")
            marks = tmp / "decal-game"
            decal_fixture(marks, 4)
            compare(tmp, marks, "decals", "wait=2")
            sheets = tmp / "sheets"
            # At 50% the R8 revealage blend falls on a rounding boundary.
            # Lavapipe resolves to 75 and SwiftShader to 74. Exercise an
            # exactly comparable blend here and both half-alpha orders in check_oit.
            oit_fixture(sheets, 4, opacity=0.75)
            compare(tmp, sheets, "weighted", "wait=2")
            history = tmp / "camera"
            motion_fixture(history, "temporal")
            compare(tmp, history, "temporal", "wait=2")
            mirrors = tmp / "mirrors"
            reflection_fixture(mirrors, budget=3, samples=4)
            compare(tmp, mirrors, "reflections", "wait=2")
            brushes = tmp / "brushes"
            solid_fixture(brushes, samples=4)
            compare(tmp, brushes, "solids", "wait=2")
            probes = tmp / "probes"
            grid_fixture(probes)
            compare(tmp, probes, "indirect", "wait=2")
            mesh_filter_fixture(tmp / "filtered", 4)
            compare(tmp, tmp / "filtered", "feedback", "wait=1")
            instance_fixture(tmp / "batched", 35)
            compare(tmp, tmp / "batched", "batches", "wait=1")
            occlusion_fixture(tmp / "wall", 4)
            compare(tmp, tmp / "wall", "uncover", "wait=2")
            deferred_fixture(tmp / "pieces", 1, 2)
            compare(tmp, tmp / "pieces", "retest", "wait=2")
            deferred_fixture(tmp / "infinite", 4, 2, reverse=True, infinite=True, switch=True)
            compare(tmp, tmp / "infinite", "reverse", "wait=2")
            cluster_fixture(tmp / "packed")
            compare(tmp, tmp / "packed", "cluster", "wait=1")
            detail_fixture(tmp / "levels")
            compare(tmp, tmp / "levels", "detail", "wait=1")
            swarm_fixture(tmp / "cubes")
            compare(tmp, tmp / "cubes", "swarm", "wait=1")
            radiance_fixture(tmp / "lamps")
            compare(tmp, tmp / "lamps", "radiance", "wait=1")
            world_fixture(tmp / "tilemap")
            compare(tmp, tmp / "tilemap", "world", "wait=1")
            shape_fixture(tmp / "layers")
            compare(tmp, tmp / "layers", "shapes", "wait=1")
            outline_fixture(tmp / "selected", samples=4, animated=True)
            compare(tmp, tmp / "selected", "outline", "wait=1")
            line_fixture(tmp / "strokes", samples=4)
            compare(tmp, tmp / "strokes", "lines", "wait=1")
            diffusion_fixture(tmp / "skin", samples=4)
            compare(tmp, tmp / "skin", "diffusion", "wait=1")
            traced = tmp / "traced"
            ray_fixture(traced)
            compare(tmp, traced, "rays", "wait=2")
            # Web starts with the first live picture. An extra headless
            # startup draw would give the moving shadow a different history.
            late = tmp / "late-mesh"
            moving_shadow(late / "stream", late_mesh=True)
            compare(late, late / "stream", "rays", "wait=2", settle=False)
            # Changing tier without resizing must also replace the reduced ray grid.
            a, b, c = ray_fixture(tmp / "reuse", reservoirs=True)
            a[260] = 2
            make_frames(tmp / "reuse", a, b, c, startup=a, save_clock=True)
            compare(tmp, tmp / "reuse", "reservoirs", "wait=2")
            spray = tmp / "spray"
            particle_fixture(spray, samples=4)
            compare(tmp, spray, "particles", "wait=2")
            animated = tmp / "rig"
            animation_fixture(animated)
            compare(tmp, animated, "animation", "wait=3")
