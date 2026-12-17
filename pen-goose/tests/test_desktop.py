"""Verify the AOT device stream, SDL window, live input and packaged replay."""
import json
import math
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import time
import wave

from steam_cases import steam_answers, steam_guest, workshop_answers, workshop_guest, workshop_scenes
from services import frame_header, kernel_context, make_guest, recorded_events
from mesh import make_frames
from audio import PLAYER, audio_blocks, check_audio_reference, check_opus_streams, check_pcm_streams
from audio_monitor import check_monitor, check_monitor_pcm
from dev import check_dev_shaders
from movie import check_movies
from test_pen_goose import ensure_rust_guest_bundle, PEN_GOOSE


def check_kernel_sizing(tmp):
    # The fixture adds nine only to the first element in each worker's
    # slice. Limit affinity to at most three CPUs and observe the game reply.
    game, _, _ = kernel_context(tmp)
    rec = game / "desktop.penrec"
    cpus = sorted(os.sched_getaffinity(0))[:3]
    env = dict(os.environ, PEN_KERNELS="1")
    for key in ("PEN_KERNEL_WORKERS", "PEN_KERNEL_DIR", "OMP_NUM_THREADS", "OMP_THREAD_LIMIT"):
        env.pop(key, None)
    affinity = ["taskset", "-c", ",".join(map(str, cpus))]
    # nproc can also observe a container CPU quota.
    available = int(subprocess.check_output([*affinity, "nproc"], env=env))
    subprocess.run([*affinity, PEN_GOOSE, "desktop", game,
                    "--size", "160x128", "--mute", "--frames", "60", "--record-input", rec],
                   env=env, check=True, timeout=15)
    rows = [e for frame in recorded_events(rec) for e in frame if e[0] in (13, 14)]
    pos = rows.index((13, 0, 0, 12, 16))
    lanes = [v for row in rows[pos+1:] for v in row[2:]]
    expected = {1: [42, 42, 55], 2: [42, 51, 55], 3: [42, 51, 64]}
    assert lanes[13:16] == expected[available], rows
    print("[PASS] desktop kernel dispatch with limited CPU affinity")


def check_mixer(tmp):
    game = tmp / "audio"
    assets = game / "assets"
    assets.mkdir(parents=True)
    (assets / "catalog.json").write_text(json.dumps({
        "meshes": [], "materials": [], "sounds": ["step.wav", "noise.sound"],
    }))
    with wave.open(str(assets / "step.wav"), "wb") as stream:
        stream.setparams((1, 2, 48000, 0, "NONE", "PCM"))
        stream.writeframes(struct.pack("<1600h", *([16384] * 800 + [-16384] * 800)))
    bus = (0.5, 24000, 0, 0, 1, 0, 0, 0, 0, 0)
    voice = (17, 0, 0, 1, -1, 1, 24000, 0, 1, 0, 0, 0)
    make_guest(game, [], buses=[bus], voices=[voice])
    blocks = list(audio_blocks(game))
    # The master glides from unity to 0.5 over a 20 ms time constant.
    for index, chunk in enumerate(blocks):
        sign = -1 if index == 1 else 1
        for i, sample in enumerate(chunk[::2]):
            target = sign*0.25*(1+math.exp(-(800*index+i)/960))
            assert abs(sample-target) < 1e-6
        assert set(chunk[1::2]) == {0.0}
    # A device requesting the same samples in uneven blocks, including
    # a full queue, must hear the same looping voice and gain envelope.
    uneven = list(audio_blocks(game, 5, sizes=[301, 0, 512, 1579, 8]))
    assert sum(uneven, ()) == sum(blocks, ())
    make_guest(game, [], voices=[(17, 3, *voice[2:])])
    assert not list(audio_blocks(game, rejected=True))
    recipe = dict(pen_sound=1, rate=8000, frames=8000, crossfade=400, seed=81, peak=0.7,
                  nodes=[dict(op="noise"), dict(op="constant", value=0.02),
                         dict(op="lowpass", input=0, coefficient=1)])
    (assets / "noise.sound").write_text(json.dumps(recipe))
    make_guest(game, [], voices=[(17, 1, *voice[2:])])
    raw = list(audio_blocks(game))
    assert raw == list(audio_blocks(game))
    assert 0.05 < max(map(abs, raw[0])) <= 0.70001
    print("[PASS] stereo device samples, voice continuity, looping, bus gain, rejection and seeded recipes")


def check_rumble(tmp):
    # Capture the commands before the SDL device. A silent frame still
    # drives both motors, with the protocol slot and bounded duration.
    game = tmp / "rumble"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    make_guest(game, [], haptics=[(1, 1.5, 0.25, 0.001), (0, 0.5, -1, 0), (3, 0, 0, 12)])
    cmd = [PLAYER, "--allow-files", game, "--", "--window", "--game", game,
           "--data", game / "data", "--size", "8x8", "--frames", "1"]
    stream = subprocess.run(cmd, input=bytes(4), capture_output=True, timeout=15, check=True).stdout
    assert struct.unpack_from("<3I", stream) == (8, 8, 1)
    assert list(struct.iter_unpack("<IIHHI", stream[12:60])) == [
        (12, 1, 65535, 16384, 16), (12, 0, 32768, 0, 50), (12, 3, 0, 0, 10000),
    ]
    assert struct.unpack_from("<I", stream, 60) == (2,)
    print("[PASS] desktop controller slot, motor strengths, duration limits and stop")


def check_window_access(tmp):
    """The device activates on demand, then the guest changes the native slider."""
    from accessibility import controls
    game = tmp / "window-controls"
    controls(game, writable=True)
    rec = game / "recording"
    cmd = [PLAYER, "--allow-files", game, "--", "--window", "--game", game,
           "--data", game / "data", "--size", "64x64", "--frames", "4", "--fps", "60",
           "--mute", "--record-input", rec]
    action = (-2, 5, 10, 72.5, 0)
    polls = [None, (-2, -1, 0, 0, 0), action, None]
    requests = b"".join(struct.pack("<I5f", 1, *e) if e else bytes(4) for e in polls)
    reply = subprocess.check_output(cmd, input=requests, timeout=30)
    assert struct.unpack_from("<4I", reply) == (0, 0, 64, 64)
    at = 16
    tick = 0
    updates = []
    while at < len(reply):
        kind = struct.unpack_from("<H", reply, at)[0]
        at += 4
        if kind == 1:
            tick += 1
        elif kind == 2:
            at += 64 * 64 * 4
        elif kind == 22:  # system cursor visibility
            at += 4
        elif kind == 26:
            length, generation, w, h, title, caption, game_lanes, tools = struct.unpack_from("<8I", reply, at)
            assert (w, h, tools) == (64, 64, 0)
            start = at + 32 + title + caption
            ui = struct.unpack_from(f"<{game_lanes}f", reply, start)
            i = 0
            while i < len(ui) and ui[i] != 10:
                i += 24 + int(ui[i+21])
            updates.append((tick, generation, ui[i+16]))
            at += 4 + length
        else:
            assert kind == 0 and at == len(reply), (kind, at)
    assert updates == [(2, 1, 50), (3, 2, 72.5)], updates
    actions = [e for frame in recorded_events(rec) for e in frame if e[0] <= 0 or e[0] == 12]
    assert actions == [(12, 5, 10, 72.5, 0)], actions
    print("[PASS] window accessibility activation, slider update and recording")


def check_clock(tmp):
    # Simulate a device that stalls the second poll. Time this at the
    # player boundary, independently of display refresh and launch cost.
    game = tmp / "clock"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    make_guest(game, [])
    cmd = [PLAYER, "--allow-files", game, "--", "--window", "--game", game,
           "--data", game / "data", "--size", "8x8", "--frames", "3"]
    rec = game / "ticks.penrec"

    def run(*options, stall=False):
        with subprocess.Popen([*cmd, *options], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as player:
            assert player.stdout.read(8) == struct.pack("<II", 8, 8)
            for i in range(3):
                assert struct.unpack("<HH", player.stdout.read(4))[0] == 1
                if i == 0:
                    start = time.monotonic()
                if stall and i == 1:
                    time.sleep(0.08)
                player.stdin.write(bytes(4))
                player.stdin.flush()
                assert player.stdout.read(4) == struct.pack("<I", 2)
                assert len(player.stdout.read(8*8*4)) == 8*8*4
            duration = time.monotonic() - start
            assert player.stdout.read(4) == bytes(4)
            assert player.wait(timeout=10) == 0
            return duration

    def ticks():
        data = rec.read_bytes()
        pos = 28 + 4 * struct.unpack_from("<I", data, 16)[0]
        while pos < len(data):
            size, elapsed = struct.unpack_from("<If", data, pos)
            yield elapsed
            pos += 12 + size * 4

    run("--record-input", rec, stall=True)
    first, second, _ = ticks()
    assert first == 0 and second >= 0.075, (first, second)
    assert run("--fps", "8", "--record-input", rec) >= 0.24
    assert list(ticks()) == [0, 0.125, 0.125]
    assert run("--replay", rec) >= 0.24
    print("[PASS] desktop wall time, fixed deadlines and replay at recorded speed")


def check_overlap(tmp):
    # A rejected second picture stops production. For a valid game, closing
    # during the third picture must finish that picture without a fourth tick.
    game = tmp / "overlap"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    valid = frame_header()
    command = [PLAYER, "--allow-files", game, "--", "--window", "--game", game,
               "--data", game / "data", "--size", "8x8", "--frames", "5", "--fps", "60"]
    polls = [struct.pack("<I5f", 1, 5, 0, x, 6, 0) for x in (2, 4, 7)]
    polls.append(struct.pack("<I", 0xffffffff))
    reference = None
    for mode in ("serial", "overlap", "gpu"):
        rec = game / (mode + ".penrec")
        args = command + ["--record-input", rec]
        responses = polls.copy()
        if mode != "serial":
            args.append("--overlap")
        if mode == "gpu":
            args.append("--gpu")
            # Reply to the shipping diagnostics adapter query and the
            # feature mask and storage budget. No per-picture reply or pixels.
            responses.insert(2, struct.pack("<II", 0, 128 << 20))
            responses.insert(0, bytes(4))
        make_frames(game, valid, [0], valid)
        result = subprocess.run(args, input=b"".join(responses), capture_output=True, timeout=15)
        assert result.returncode == 1 and b"header.magic at frame lane 0" in result.stderr, result.stderr
        if mode != "gpu":
            # Two polls and only the first accepted picture, then shutdown.
            assert len(result.stdout) == 8 + 2*4 + (4+8*8*4) + 4
        make_frames(game, valid, valid, valid)
        result = subprocess.run(args, input=b"".join(responses), capture_output=True, timeout=15)
        assert result.returncode == 0 and b"frames=3" in result.stderr and b"rejected=0" in result.stderr, result.stderr
        frames = list(recorded_events(rec))
        assert len(frames) == 3 and [e[2] for f in frames for e in f if e[0] == 5] == [2, 4, 7], frames
        if reference is None:
            reference = rec.read_bytes()
        assert rec.read_bytes() == reference
        if mode != "gpu":
            # The overlapped player has already polled tick two when it
            # sends the first picture. Both versions send three pictures.
            wire = result.stdout[8:]
            poll = 1 | (800 << 16)
            assert struct.unpack_from("<II", wire) == (poll, 2 if mode == "serial" else poll)
            assert len(wire) == 4*4 + 3*(4+8*8*4) + 4
    print("[PASS] early input, rejected picture, close during presentation and unchanged recording")


def check_urls(tmp):
    # Terminate the device protocol here. No address reaches the system browser.
    game = tmp / "links"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    first = "https://example.invalid/東京?x=1&y=2"
    limit = "http://" + "🙂"*510 + "a"
    invalid = ["file:///tmp/test", "https://a\u2002b", 'http://a"b', "http://a\0", limit+"b"]
    requests = [(index, 2, 0, [0]*4, list(map(ord, url)))
                for index, url in enumerate([first, limit, *invalid], 1)]
    make_guest(game, [*requests, (8, 2, 3, [0]*4, [])])
    rec = game / "test.penrec"
    args = [PLAYER, "--allow-files", game, "--", "--window", "--game", game,
            "--data", game / "data", "--size", "8x8", "--frames", "2"]
    replies = struct.pack("<6I", 0, 1, 0, 0, 1, 0)
    output = subprocess.run(args + ["--record-input", rec], input=replies, capture_output=True,
                            timeout=15, check=True).stdout
    expected = b"".join(struct.pack("<II", 16, len(b)) + b for b in (first.encode(), limit.encode()))
    assert output[12:12+len(expected)] == expected
    assert struct.unpack_from("<I", output, 12+len(expected)) == (2,)
    answers = [e for e in list(recorded_events(rec))[1] if e[0] == 13]
    assert answers == [(13, 0, 1, 1, 0), (13, 1, 2, 0, 0),
                       *((13, 2, i, 0, 0) for i in range(3, 8)), (13, 3, 8, 0, 0)], answers
    replay = subprocess.run(args + ["--replay", rec], input=bytes(8), capture_output=True,
                            timeout=15, check=True)
    assert first.encode() not in replay.stdout
    print("[PASS] HTTP address policy, Unicode byte limit, unavailable device and replay")


def check_workshop(tmp, game, env):
    data, scene, original, installed = workshop_scenes(tmp)
    workshop_guest(game)
    log = tmp / "workshop.log"
    rec = tmp / "workshop.penrec"
    env = dict(env, PEN_TEST_WORKSHOP=str(tmp), PEN_TEST_LOG=str(log))
    result = subprocess.run([PEN_GOOSE, "desktop", game, "--mute", "--size", "64x64",
                             "--data", data, "--frames", "4", "--record-input", rec],
                            capture_output=True, env=env, text=True, timeout=15)
    assert result.returncode == 0, result.stderr
    calls = log.read_text().splitlines()
    workshop_answers(rec, calls, scene, installed)
    uploads = [Path(p) for p in calls if p.startswith("/")]
    assert len(set(uploads)) == 2 and not any(p.exists() for p in uploads)
    scene.write_bytes(original)
    log.unlink()
    subprocess.run([PEN_GOOSE, "run", game, "--headless", "--size", "64x64", "--data", data, "--replay", rec],
                   env=env, check=True, timeout=15)
    assert not log.exists() and scene.read_bytes() == original
    print("[PASS] Workshop callbacks, 64-bit IDs, private scene staging, validation and replay")


def check_steam_diagnostics(args, env, log):
    def probe(plan, **options):
        local = dict(env, PEN_TEST_STATS="1", PEN_STEAM_DEBUG=plan, **options)
        del local["PEN_STEAM"]
        run = subprocess.run(args, env=local, capture_output=True, text=True, timeout=15)
        assert run.returncode == 0, run.stderr
        calls = log.read_text().splitlines() if log.exists() else []
        log.unlink(missing_ok=True)
        return run.stderr, calls

    out, calls = probe("unlock=A,list clear=A list\nstat=score=2147483646 add=score=7 show=score "
                       "statf=speed=1.5 show=speed reset overlay cloud show=unknown")
    assert "13 steps, 1 failed" in out and "A: unlocked" in out and "A: locked" in out, out
    assert out.count("score = 2147483647") == 2 and out.count("speed = 1.5") == 2, out
    assert "overlay is enabled" in out and "cloud holds existing.save (64 bytes)" in out, out
    assert calls.count("reset") == 1 and calls[2:4] == ["free", "free"], calls
    assert [op for op in calls if "probe" in op] == ["write probe", "read probe", "delete probe"], calls
    for option in ("PEN_TEST_OFF", "PEN_TEST_EXISTS", "PEN_TEST_SHORT"):
        out, calls = probe("cloud", **{option: "1"})
        assert "1 steps, 1 failed" in out, out
        assert ("delete probe" in calls) == ("write probe" in calls) == (option == "PEN_TEST_SHORT"), calls
    out, calls = probe("reset stat=score=2147483648")
    assert "PEN_STEAM_DEBUG" in out and "reset" not in calls, (out, calls)
    out, calls = probe("reset", PEN_TEST_OTHER="1")
    assert "waiting for" in out and "reset" not in calls, (out, calls)
    out, calls = probe("reset", PEN_STEAM_APP_ID="123456789", PEN_TEST_RESTART="1")
    assert calls == ["restart"], (out, calls)
    out, calls = probe("list", PEN_STEAM_APP_ID="123456789")
    assert calls[:2] == ["restart", "init"] and "1 steps, 0 failed" in out, (out, calls)
    print("[PASS] Steam diagnostics, local stats callback, cloud probe cleanup and restart decision")


def check_steam(tmp):
    # Compile a local ABI fixture so testing does not need Steam or an account.
    game = tmp / "steam"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    library = game / "libsteam_api.so"
    subprocess.run(["cc", "-shared", "-fPIC", Path(__file__).with_name("steam_fixture.c"),
                    "-o", library], check=True)
    log = game / "calls"
    env = dict(os.environ, LD_LIBRARY_PATH=str(game), SteamAppId="123456789",
               PEN_STEAM="1", PEN_TEST_LOG=str(log))
    env.pop("PEN_TEST_REFUSE", None)
    steam_guest(game)
    rec = tmp / "steam.penrec"
    args = [PEN_GOOSE, "desktop", game, "--size", "64x64", "--frames", "3",
            "--data", tmp / "steam-data", "--mute"]
    for enabled in (False, True):
        run = subprocess.run([*args, "--record-input", rec],
                             env=env if enabled else dict(env, PEN_TEST_REFUSE="1"),
                             capture_output=True, text=True, timeout=15)
        assert run.returncode == 0, run.stderr
        steam_answers(rec, log.read_text().splitlines(), enabled)
        log.unlink()
    subprocess.run([PEN_GOOSE, "run", game, "--headless", "--size", "64x64", "--replay", rec],
                   env=env, check=True, timeout=15)
    assert not log.exists()
    check_steam_diagnostics(args, env, log)
    check_workshop(tmp, game, env)
    print("[PASS] Steam SDK stand-in, overlay focus, stats, achievements, presence, actions and replay")


def check_clipboard(tmp):
    # Only called from the private Xvfb session. Copy before any paste.
    game = tmp / "clipboard"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    chars = list(map(ord, "λ🙂語A"))
    zeros = [0] * 4
    make_guest(game, [(31, 1, 0, zeros, chars), (32, 1, 1, zeros, []),
                      (33, 1, 9, zeros, []), (34, 1, 0, zeros, [65, 0, 66])])
    rec = tmp / "clipboard.penrec"
    cmd = [PEN_GOOSE, "desktop", game, "--size", "64x64", "--frames", "2",
           "--data", tmp / "device-data", "--record-input", rec]
    for enabled in (False, True):
        run = subprocess.run(cmd + (["--clipboard"] if enabled else []), capture_output=True,
                             text=True, timeout=15)
        assert run.returncode == 0 and "rejected=0" in run.stderr, run.stderr
        replies = [e for e in list(recorded_events(rec))[1] if e[0] in (13, 14)]
        if enabled:
            assert replies == [(13, 0, 31, 4, 0), (13, 0, 32, 0, 4),
                               (14, 32, *chars[:3]), (14, 32, chars[3], 0, 0),
                               (13, 3, 33, 0, 0), (13, 2, 34, 0, 0)], replies
        else:
            assert replies == [(13, 1, 31, 0, 0), (13, 1, 32, 0, 0),
                               (13, 3, 33, 0, 0), (13, 1, 34, 0, 0)], replies
    subprocess.run([PEN_GOOSE, "run", game, "--headless", "--size", "64x64", "--replay", rec],
                   timeout=15, check=True)
    print("[PASS] opt-in Unicode clipboard, recorded replies and headless replay")


def check_display(tmp, gpu=False):
    # This Xvfb has one 640x480 output. Query after each transition to
    # observe SDL's actual state, including following a failed request.
    game = tmp / ("display-gpu" if gpu else "display")
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    settings = game / "data/display.json"
    rec = game / "display.penrec"
    trace = game / "display.trace"
    query = (3, [0] * 4)
    sequence = [query, (4, [1, 480, 360, 0]), query, (4, [2, 481, 360, 0]), query,
                (4, [2, 640, 480, 0]), query, (4, [0, 400, 300, 0]), query,
                (4, [1, 480, 360, 0]), (4, [0, 319, 240, 0]), (4, [0, 400.5, 300, 0]), query]

    def play(ops, *extra, expected=(480, 360)):
        from PIL import Image
        shot = game / "viewport.png"
        requests = [(n, 3, op, args, []) for n, (op, args) in enumerate(ops, 1)]
        make_guest(game, requests, second_frame="(local.set $reply (i32.const 16384))")
        flags = ["--gpu", "--overlap"] if gpu else []
        cmd = [PEN_GOOSE, "desktop", game, *flags, "--data", settings.parent, "--mute",
               "--frames", "2", "--shot", shot, "--record-input", rec, "--trace", trace, *extra]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=15)
        assert run.returncode == 0 and "rejected=0" in run.stderr, run.stderr
        with Image.open(shot) as image:
            assert image.size == expected, (image.size, expected)
        shot.unlink()
        replies = [e for e in list(recorded_events(rec))[1] if e[0] in (13, 14)]
        answers = {}
        for kind, a, b, c, d in replies:
            if kind == 13:
                answers[b] = (a, c, d, [])
            else:
                answers[a][3].append((b, c, d))
        assert list(answers) == list(range(1, len(ops) + 1)), replies
        return answers

    answers = play(sequence, "--size", "400x320")
    for rid, mode, w, h in [(1, 0, 400, 320), (3, 1, 480, 360), (5, 1, 480, 360),
                            (7, 2, 640, 480), (9, 0, 400, 300), (13, 1, 480, 360)]:
        status, current, lanes, sizes = answers[rid]
        assert (status, current, lanes) == (0, mode, len(sizes) * 3), answers
        assert sizes[0] == (w, h, 0) and (640, 480, 1) in sizes[1:], answers
        assert [s[:2] for s in sizes[1:]] == sorted({s[:2] for s in sizes[1:]}), sizes
    for rid, mode in [(2, 1), (6, 2), (8, 0), (10, 1)]:
        assert answers[rid] == (0, mode, 0, []), answers
    for rid in (4, 11, 12):
        assert answers[rid] == (2, 0, 0, []), answers
    assert json.loads(settings.read_text()) == [1, 480, 360]
    saved = settings.stat().st_mtime_ns
    replay = game / "replay.trace"
    subprocess.run([PEN_GOOSE, "run", game, "--headless", "--data", settings.parent,
                    "--size", "400x320", "--replay", rec, "--trace", replay], check=True, timeout=15)
    assert trace.read_bytes() == replay.read_bytes()
    restored = play([query])[1]
    assert restored[1] == 1 and restored[3][0] == (480, 360, 0), restored
    sized = play([query], "--size", "400x320", expected=(400, 320))[1]
    assert sized[1] == 0 and sized[3][0] == (400, 320, 0), sized
    assert settings.stat().st_mtime_ns == saved
    print("[PASS] display modes, rejected sizes, saved choice, explicit size and replay", "GPU" if gpu else "SDL")


def check_local_picture(tmp):
    # Compare what the device actually displayed to a readback. An odd
    # width exercises WebGPU row padding. The first picture is different
    # so a device stuck on the first frame cannot pass.
    from PIL import Image, ImageGrab
    game = tmp / "local-picture"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    first = frame_header()
    second = first.copy()
    second[52:55] = [0.2, 0.6, 0.1]
    make_frames(game, first, second)
    common = [game, "--gpu", "--size", "259x171", "--data", game / "data"]
    shot = game / "second.png"
    subprocess.run([PEN_GOOSE, "run", *common, "--headless", "--frames", "2", "--shot", shot], check=True, timeout=30)
    expected = Image.open(shot).convert("RGB")
    assert expected.getpixel((0, 0))[1] > 50
    # Immediate presentation can complete in less than one screen poll.
    rec = game / "local.penrec"
    cmd = [PEN_GOOSE, "desktop", *common, "--overlap", "--fps", "60", "--frames", "45",
           "--mute", "--record-input", rec]
    env = dict(os.environ, PEN_GPU_SURFACE_LOG="1")
    with subprocess.Popen(cmd, env=env, stderr=subprocess.PIPE, text=True) as proc:
        seen = False
        deadline = time.monotonic() + 15
        while proc.poll() is None and time.monotonic() < deadline:
            screen = ImageGrab.grab(xdisplay=os.environ["DISPLAY"]).convert("RGB")
            x, y = (screen.width - 259) // 2, (screen.height - 171) // 2
            if screen.crop((x, y, x + 259, y + 171)).tobytes() == expected.tobytes():
                seen = True
                break
            time.sleep(0.03)
        _, log = proc.communicate(timeout=10)
        assert seen and proc.returncode == 0 and "frames=45" in log, log
        if "surface=1 " in log:
            assert "readbacks=0 presented=45" in log, log
    # Verify explicit immediate present mode, startup phases, mixed mid-run shot,
    # windowed replay and SDL2 fallback on the same odd-width scene.
    imm = subprocess.run(
        [PEN_GOOSE, "desktop", *common, "--overlap", "--fps", "60", "--frames", "12", "--mute"],
        env=dict(env, PEN_PRESENT_MODE="immediate", PEN_STARTUP="1"),
        capture_output=True, text=True, timeout=30, check=True,
    )
    assert "GPU adapter found" in imm.stderr and "GPU device open" in imm.stderr and "GPU ready" in imm.stderr, imm.stderr
    if "surface=1 " in imm.stderr:
        assert "present_mode=3 readbacks=0 presented=12" in imm.stderr, imm.stderr
    shots = game / "mixed-shots"
    mixed = subprocess.run(
        [PEN_GOOSE, "desktop", *common, "--fps", "60", "--frames", "15", "--mute",
         "--shots", shots, "--script", "wait=5 shot=mid wait=5", "--shot", game / "final.png"],
        env=env, capture_output=True, text=True, timeout=30, check=True,
    )
    assert Image.open(shots / "mid.png").convert("RGB").tobytes() == expected.tobytes()
    assert (game / "final.png").read_bytes() == shot.read_bytes()
    if "surface=1 " in mixed.stderr:
        assert "readbacks=2 presented=15" in mixed.stderr, mixed.stderr
    rep = subprocess.run(
        [PEN_GOOSE, "desktop", *common, "--fps", "60", "--frames", "45", "--replay", rec, "--mute"],
        env=dict(env, PEN_GPU_TIMES="1", PEN_FRAME_TIMES="1"),
        capture_output=True, text=True, timeout=30, check=True,
    )
    assert rep.stderr.count("gpu at ") == 45 and "frame 45:" in rep.stderr, rep.stderr
    if "surface=1 " in rep.stderr:
        assert "readbacks=0 presented=45" in rep.stderr, rep.stderr
    fb_cmd = [PEN_GOOSE, "desktop", *common, "--overlap", "--fps", "60", "--frames", "20", "--mute"]
    with subprocess.Popen(fb_cmd, env=dict(env, PEN_GPU_SURFACE="0"), stderr=subprocess.PIPE, text=True) as proc:
        seen_fb = False
        deadline = time.monotonic() + 15
        while proc.poll() is None and time.monotonic() < deadline:
            screen = ImageGrab.grab(xdisplay=os.environ["DISPLAY"]).convert("RGB")
            x, y = (screen.width - 259) // 2, (screen.height - 171) // 2
            if screen.crop((x, y, x + 259, y + 171)).tobytes() == expected.tobytes():
                seen_fb = True
                break
            time.sleep(0.03)
        _, fb_log = proc.communicate(timeout=10)
        assert seen_fb and proc.returncode == 0 and "surface=0 " in fb_log and "presented=0" in fb_log, fb_log
    print("[PASS] device-local GPU picture matches offscreen pixels during overlapped play")


def check_shortcuts(tmp, game):
    import re
    import tarfile

    path = tmp / "shortcuts"
    path.mkdir()
    rec = path / "live.penrec"
    trace = path / "live.trace"
    play = [PEN_GOOSE, "run", "--game", game, "--size", "320x240", "--data", path, "--mute"]
    cmd = [*play, "--window", "--overlap", "--frames", "225", "--fps", "60",
           "--record-input", rec, "--trace", trace]
    reports = []

    def keys(*args):
        subprocess.run(["xdotool", "key", "--delay", "9", *args], check=True, timeout=5)

    def report():
        # A report confirms the transport command was processed, including
        # while paused. Wait for the file before issuing another command.
        keys("ctrl+shift+b")
        end = time.monotonic() + 5
        while time.monotonic() < end:
            found = set((path / "reports").glob("*.penbug")).difference(reports)
            if found:
                reports.append(found.pop())
                return
            assert proc.poll() is None, proc.stderr.read()
            time.sleep(0.02)
        raise AssertionError(f"no report after {len(reports)} commands")

    with subprocess.Popen(cmd, stderr=subprocess.PIPE, text=True) as proc:
        try:
            end = time.monotonic() + 10
            while True:
                windows = subprocess.run(["xdotool", "search", "--onlyvisible", "--name", "^Pen$"],
                                         capture_output=True, text=True)
                if windows.stdout:
                    break
                assert proc.poll() is None, proc.stderr.read()
                assert time.monotonic() < end, "no SDL window"
                time.sleep(0.03)
            time.sleep(0.35)
            window = subprocess.check_output(
                ["xdotool", "search", "--onlyvisible", "--name", "^Pen$"], text=True
            ).splitlines()[0]
            subprocess.run(["xdotool", "windowfocus", window], check=True)
            keys("F11", "F11", "ctrl+shift+p")
            report()
            keys("ctrl+shift+period")
            report()
            keys("ctrl+shift+comma")
            report()
            keys("ctrl+shift+r")
            report()
            assert proc.wait(timeout=15) == 0, proc.stderr.read()
        finally:
            if proc.poll() is None:
                proc.kill()

    positions = []
    for path in reports:
        with tarfile.open(path) as archive:
            positions.append(int(re.search(rb"at frame (\d+)", archive.extractfile("report.txt").read())[1]))
            assert b"Windowed software renderer" in archive.extractfile("log.txt").read()
    first, stepped, rewound, replaying = positions
    assert (stepped, rewound) == (first + 1, first) and replaying < first, positions
    reserved = {1114635, *map(ord, "BPR,.")}  # F11 and physical Ctrl+Shift shortcuts
    events = [e for batch in recorded_events(rec) for e in batch]
    assert all(e[0] >= 0 and (e[0] not in (1, 2) or e[1] not in reserved) for e in events), events
    final = {int(row.split()[0]): row for row in trace.read_bytes().splitlines()}
    replay = tmp / "shortcuts.trace"
    subprocess.run([*play, "--headless", "--replay", rec, "--trace", replay], check=True, timeout=15)
    assert replay.read_bytes().splitlines() == [final[i] for i in range(len(final))]
    print("[PASS] SDL host shortcuts, paused step, rewind, recent replay, reports and recorded guest input")


def check_device(tmp, gpu=False):
    # Run inside an isolated X server. No interaction with the user's desktop.
    from PIL import Image, ImageChops, ImageGrab
    game, _ = ensure_rust_guest_bundle(tmp)
    archive = tmp / "example.tar"
    flags = ["--gpu"] if gpu else []
    # Replay the compiled guest's recording in the interpreter.
    aot = ["--aot"] if gpu and PLAYER.with_name("pen-guest").exists() else []
    subprocess.run([PEN_GOOSE, "build", "--desktop", *flags, *aot, "--game", game, "--out", archive], check=True)
    target = tmp / "package"
    target.mkdir()
    subprocess.run(["tar", "xf", archive, "-C", target], check=True)
    # Exercise both shipping device entry points with only the local ABI
    # fixture. A relaunch must stop before any game or display is created.
    library = tmp / "libsteam_api.so"
    subprocess.run(["cc", "-shared", "-fPIC", Path(__file__).with_name("steam_fixture.c"),
                    "-o", library], check=True)
    calls = tmp / "restart-log"
    local = dict(os.environ, LD_LIBRARY_PATH=str(tmp), PEN_TEST_LOG=str(calls),
                 PEN_STEAM_APP_ID="123456789", PEN_TEST_RESTART="1")
    for key in ("PEN_STEAM", "PEN_STEAM_DEBUG", "SteamAppId", "SteamGameId"):
        local.pop(key, None)
    for option in ([], ["--headless"]):
        subprocess.run(["./play", *flags, *option, "--frames", "1"], cwd=target, env=local, check=True, timeout=30)
        assert calls.read_text().splitlines() == ["restart"]
    rec = target / "demo.penrec"
    final = target / "last.png"
    # Xvfb can present 90 frames before xdotool releases Right.
    # Give the input sequence a fixed interval even without display sync.
    cmd = ["./play", *flags, "--size", "320x240", "--fps", "60", "--frames", "90", "--shot", final.name,
           "--audio-buffer", "256", "--record-input", rec.name]
    with subprocess.Popen(cmd, cwd=target, stderr=subprocess.PIPE, text=True) as proc:
        try:
            # SDL may replace the initial X window while creating a renderer.
            # Resolve the window id only after a frame has actually been painted.
            deadline = time.monotonic() + 15
            while True:
                assert proc.poll() is None, proc.stderr.read()
                live = ImageGrab.grab(xdisplay=os.environ["DISPLAY"]).convert("RGB")
                colors = live.getcolors(1 << 20)
                if colors is None or len(colors) > 2:
                    break
                assert time.monotonic() < deadline, "no frame presented"
                time.sleep(0.03)
            window = subprocess.check_output(
                ["xdotool", "search", "--onlyvisible", "--name", "^Pen$"], text=True
            ).splitlines()[0]
            subprocess.run(["xdotool", "windowfocus", window, "keydown", "Right",
                            "mousemove", "--window", window, "40", "60", "click", "5"], check=True)
            time.sleep(0.25)
            subprocess.run(["xdotool", "keyup", "Right"], check=True)
            _, log = proc.communicate(timeout=30)
            assert proc.returncode == 0 and "rejected=0" in log, log
        finally:
            if proc.poll() is None:
                proc.kill()
    events = [ev for frame in recorded_events(rec) for ev in frame]
    assert any(ev[:2] == (1, 1114369) for ev in events), events[:20]
    assert any(ev[:2] == (2, 1114369) for ev in events)
    assert any(ev[0] == 5 and ev[2:4] == (40, 60) for ev in events)
    assert (6, 0, 40, 60, 100) in events and all(ev[0] != 22 for ev in events), events[:20]
    replay = subprocess.run([PEN_GOOSE, "run", game, *flags, "--headless", "--size", "320x240", "--replay", rec,
                             "--shot", tmp / "replay.png"], text=True, capture_output=True, check=True)
    assert replay.stdout.split("fnv1a=")[1].split()[0] in log
    assert final.read_bytes() == (tmp / "replay.png").read_bytes()
    if gpu:
        # A shipping GPU package must also replay on a machine without SDL devices.
        env = dict(os.environ, SDL_VIDEODRIVER="invalid", SDL_AUDIODRIVER="invalid")
        env.pop("DISPLAY", None)
        env.pop("WAYLAND_DISPLAY", None)
        result = subprocess.run(
            ["./play", "--headless", "--gpu", "--size=320x240", f"--replay={rec.name}",
             "--shot=offscreen.png"],
            cwd=target, env=env, text=True, capture_output=True, timeout=30, check=True,
        )
        assert result.stdout.split("fnv1a=")[1].split()[0] in log
        assert final.read_bytes() == (target / "offscreen.png").read_bytes()
        print("[PASS] package GPU replay without display or audio devices", *aot)
    # Send the verified reference frame through SDL and sample the X11 window.
    with subprocess.Popen([target / "pen-window"], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as dev:
        try:
            img = Image.open(final).convert("RGBA")
            dev.stdin.write(struct.pack("<III", 320, 240, 2) + img.tobytes() + struct.pack("<I", 1))
            dev.stdin.flush()
            count, requested = struct.unpack("<HH", dev.stdout.read(4))
            assert requested > 0
            dev.stdout.read(count * 20)
            actual = ImageGrab.grab(xdisplay=os.environ["DISPLAY"]).convert("RGB")
            x, y = (actual.width - 320) // 2, (actual.height - 240) // 2
            assert ImageChops.difference(img.convert("RGB"), actual.crop((x, y, x+320, y+240))).getbbox() is None
            dev.stdin.write(bytes(4))
            dev.stdin.flush()
            assert dev.wait(timeout=5) == 0
        finally:
            if dev.poll() is None:
                dev.kill()
    print("[PASS] packaged SDL2 player, X11 pixels, keyboard, mouse and 90-frame replay", *flags, *aot)
    if gpu:
        check_dev_shaders(PEN_GOOSE, tmp, game)
    else:
        check_shortcuts(tmp, game)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/var/tmp") as tmp:
        if sys.argv[1:] == ["--virtual-gpu"]:
            check_device(Path(tmp), gpu=True)
            check_display(Path(tmp), gpu=True)
            check_local_picture(Path(tmp))
            from viewport import check_selection
            check_selection(PEN_GOOSE, Path(tmp))
        elif sys.argv[1:] == ["--virtual-display"]:
            check_device(Path(tmp))
            check_display(Path(tmp))
            if Path(PEN_GOOSE).with_name("pen-socket").is_file():
                check_monitor(PEN_GOOSE, Path(tmp))
            check_clipboard(Path(tmp))
            check_steam(Path(tmp))
            check_kernel_sizing(Path(tmp))
            check_opus_streams(Path(tmp))
        else:
            gpu = sys.argv[1:] == ["--gpu"]
            check_movies(PEN_GOOSE, Path(tmp), gpu)
            if not gpu:
                check_mixer(Path(tmp))
                check_rumble(Path(tmp))
                check_urls(Path(tmp))
                check_window_access(Path(tmp))
                check_clock(Path(tmp))
                check_overlap(Path(tmp))
                check_monitor_pcm(Path(tmp))
                check_audio_reference(Path(tmp))
                check_pcm_streams(Path(tmp))
            mode = "--virtual-gpu" if gpu else "--virtual-display"
            # ImageGrab opens short-lived clients while SDL is starting.
            # Keep Xvfb alive between those connections so the server never
            # resets underneath the player when the last grab disconnects.
            subprocess.run(["xvfb-run", "-a", "-s", "-screen 0 640x480x24 -noreset",
                            sys.executable, __file__, mode],
                           env={**os.environ, "SDL_VIDEODRIVER": "x11", "SDL_AUDIODRIVER": "dummy",
                                "SDL_RENDER_DRIVER": "software"}, check=True, timeout=60)
