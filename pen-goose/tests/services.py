"""Drive service requests through a real Wasm session and inspect recorded input."""
import json
import os
from pathlib import Path
import struct
import subprocess


def fnv(data):
    h = 0xcbf29ce484222325
    for byte in data:
        h = (h ^ byte) * 0x100000001B3 & 0xFFFFFFFFFFFFFFFF
    return h


def frame_header(schema=1):
    """Minimal frame accepted by the three-dimensional Pen renderer."""
    header = [4670534, schema] + [0] * 264
    header[60] = 1  # light direction
    header[127] = header[229] = 1  # fog height and noise scale
    header[183:193] = [-6, 6, 3, 1, .1, .9, 0, -10, 6, .18]
    header[198:201] = [1, .18, 1]  # grade contrast, pivot, saturation
    header[205:211] = [1] * 6  # gamma and gain
    return header


def packet(lanes):
    raw = struct.pack(f"<I{len(lanes)}f", len(lanes), *lanes)
    return "".join(f"\\{b:02x}" for b in raw)


def make_guest(game, requests, finish="i32.const 0", preferences=(), flags=(), sounds=(), buses=(), voices=(),
               second_frame="", haptics=(), live_tick="", ui=(), clear=(0, 0, 0), declarations="", exchange="exchange"):
    header = frame_header()
    header[52:55] = clear
    header[7] = len(sounds)
    header[249] = len(haptics)
    nodes = [value for node in ui for value in node]
    header[159:161] = [len(ui), len(nodes)]
    header[11] = len(preferences)
    header[163:165] = [len(buses), len(voices)]
    for flag in flags:
        header[flag] = 1
    body = []
    for rid, service, op, numbers, values in requests:
        body.extend([rid, service, op, *numbers, len(values), *values])
    header[161:163] = [len(requests), len(body)]
    source = Path(__file__).with_suffix(".wat").read_text()
    source = source.replace("EXTRA_DECLARATIONS", declarations)
    source = source.replace("(call $exchange", f"(call ${exchange}")
    source = source.replace("LIVE_TICK", live_tick)
    source = source.replace("FINISH", finish).replace("SECOND_LIVE_FRAME", second_frame)
    source = source.replace("HANDSHAKE", packet([4670544, 2, 1, int(14 in flags or 15 in flags)]))
    source = source.replace("STARTUP", packet([2, *frame_header()]))
    clips = [lane for sound in sounds for lane in sound]
    mix = [lane for item in (*buses, *voices) for lane in item]
    pulses = [lane for pulse in haptics for lane in pulse]
    source = source.replace("FRAME", packet([2, *header, *clips, *preferences, *nodes, *body, *mix, *pulses]))
    wat = game / "services.wat"
    wasm = game / "game.wasm"
    wat.write_text(source)
    subprocess.run(["wat2wasm", "--enable-tail-call", wat, "-o", wasm], check=True)

    # One fixed-width f32 kernel with a variable-length f32 context.
    fixed = bytes([1, 6, 1, 3]) + bytes(8)
    context = bytes([3, 6, 0]) + bytes(8)
    manifest = (b"\x0dsquid:kernels" + bytes([1, 0x80, 0x08, 1]) +
                b"\x03add\x01" + fixed * 2 + struct.pack("<QQQ", 0, 0, 17) +
                context + b"\x07prepare\x05clear")
    with wasm.open("ab") as out:
        abi = b"\x09squid:abi\x08\3\3add\6\6\7prepare\6\0\5clear\0\0\0"
        out.write(bytes([0, len(abi)]) + abi)
        out.write(b"\0\x12\x10squid:invocation\x01")
        out.write(bytes([0, len(manifest)]) + manifest)


def development_steps(game, count):
    # Every explicit step retries even after a rejected frame paused play.
    return [game / "game.wasm", "--dev-session", game, "--frames", str(count), "--script", f"step={count}"]


def recorded_events(path):
    data = path.read_bytes()
    assert data[:8] == b"PENREC\0\0"
    pos = 28 + 4 * struct.unpack_from("<I", data, 16)[0]
    while pos < len(data):
        size, = struct.unpack_from("<I", data, pos)
        pos += 4
        lanes = struct.unpack_from(f"<{size}f", data, pos)
        assert size == 5 + 5 * lanes[3]
        yield [lanes[i:i+5] for i in range(5, size, 5)]
        pos += 4 * size + 8


def simulate(pen, game, requests, script="wait=2", language="sv-SE"):
    make_guest(game, requests)
    rec = game / "test.penrec"
    env = dict(os.environ, PEN_LOCALE=language, LC_ALL="en_US.UTF-8", PEN_KERNELS="1")
    run = subprocess.run([pen, "run", game, "--script", script, "--record-input", rec],
                         env=env, text=True, capture_output=True)
    assert run.returncode == 0, (run.stdout, run.stderr)
    return run, list(recorded_events(rec))


def check_locale(pen, game):
    base = {"items": {"one": "{count} item", "other": "{count} items"}, "menu": ["Play", "Exit"]}
    (game / "text.json").write_text(json.dumps(base))
    locales = game / "locales"

    def probe(language, table, counts=(), keys=()):
        (locales / (language + ".json")).write_text(json.dumps(table))
        requests = [(1, 12, 1, [0]*4, [])]
        for count in counts:
            requests.append((len(requests)+1, 12, 2, [count, 0, 0, 0], []))
        for key, count in keys:
            requests.append((len(requests)+1, 12, 0, [count, 1, 0, 0], list(map(ord, key))))
        _, events = simulate(pen, game, requests, language=language.replace("-", "_")+".UTF-8")
        replies = []
        for kind, a, b, c, d in events[1]:
            if kind == 13:
                assert a == 0 and b == len(replies)+1, (language, events)
                replies.append([c, int(d), []])
            elif kind == 14:
                replies[-1][2].extend((b, c, d))
        assert len(replies) == len(requests), (language, replies)
        return [(value, "".join(chr(int(v)) for v in data[:size])) for value, size, data in replies]

    assert probe("pt-Latn-PT", {"title": "{count}"}, [0, 1, 1e6],
                 [("title", 2.5), ("items", 2.5), ("menu.1", 0)]) == [
        (0, "pt-Latn-PT"), (5, ""), (1, ""), (4, ""), (0, "2,5"), (0, "2.5 items"), (0, "Exit")]
    assert probe("sv-SE", {"title": "Bad", "invalid": {"one": "Bad"}}) == [(0, "sv")]
    assert probe("sv", {"title": "{count}"}, (), [("title", -0.0001), ("title", 0.0625)]) == [
        (0, "sv"), (0, "0"), (0, "0,062")]
    for tag, counts, categories in [
        ("lv", [0.11, 0.1, 2, 20], [0, 1, 5, 0]),
        ("sr", [1.01, 1.02, 1.11, 1.12], [1, 3, 5, 5]),
        ("cy", [0, 1, 2, 3, 6, 8], [0, 1, 2, 3, 4, 5]),
        ("he", [0, 0.5, 1, 2], [5, 1, 1, 2]),
        ("fr", [0, 1.1, 2, 1e6], [1, 1, 5, 4]),
    ]:
        got = [value for value, _ in probe(tag, {}, counts)[1:]]
        assert got == categories, (tag, got)
    assert probe("ar", {"words": ["سلام", "Score: 12 نقطة"]}, (),
                 [("words.0", 0), ("words.1", 0), ("items", 1)]) == [
        (1, "ar"), (1, "\ufee1\ufefc\ufeb3\0سلام"),
        (0, "Score: 12 \ufe94\ufec4\ufed8\ufee7\0Score: 12 نقطة"), (0, "1 item")]
    assert probe("he", {"title": "שלום (12)"}, (), [("title", 0)]) == [
        (1, "he"), (1, "(12) םולש\0שלום (12)")]
    assert probe("he", {"title": "abc \u2067שלום\u2069 25"}, (), [("title", 0)]) == [
        (1, "he"), (0, "abc םולש 25\0abc \u2067שלום\u2069 25")]
    # Compare both glyph order and the untouched speech suffix with Rust Pen.
    # Include adjacent isolates, X9 cluster boundaries, L1 and deep overflow.
    lines = [
        ("١\t(٢)", 0, "١\t(٢)"),
        ("abc \u2029אב 1", 0, "abc \u20291 בא"),
        ("1\u2069אב", 1, "בא1"),
        ("אב⟨abc⟩א", 1, "א⟩abc⟨בא"),
        ("١(٢)\u0331", 0, "(\u0331٢)١"),
        ("A\u200f[א]\u200d\u20d6", 0, "A\u20d6[א]"),
        ("א12#%.12ב", 1, "ב12.12#%א"),
        ("\u202ea\u202ab\u202c\u2066c\u2069\u202ad\u202ce\u202c", 0, "edcba"),
        ("(1)אבabc\u2066אב\u2069(1)\u20671(1)١\u2068", 1, "١(1)1(1)באabcבא(1)"),
        ("\u2067"*130 + "Aאב" + "\u2069"*130 + "B", 0, "באAB"),
        ("\u0590abc", 1, "abc\u0590"),
    ]
    table = {"lines": [s for s, _, _ in lines]}
    results = probe("he", table, (), [(f"lines.{i}", 0) for i in range(len(lines))])
    for (source, rtl, glyphs), reply in zip(lines, results[1:], strict=True):
        expected = glyphs if source == glyphs else glyphs + "\0" + source
        assert reply == (rtl, expected), (source, reply, expected)
    print("[PASS] locale fallback, plural counts, Arabic joining, bidi controls, brackets and speech")


def check_services(pen, tmp):
    game = Path(tmp) / "services"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":["bell.wav"]}')
    (game / "assets/captions.json").write_text('{"bell.wav":"Bell"}')
    (game / "text.json").write_text('{"key":"Continue"}')
    (game / "locales").mkdir()
    (game / "locales/sv.json").write_text('{"key":"Fortsätt"}')
    zeros = [0] * 4
    epoch = [1, 0, 0, 0]
    binding = [17, 0, 0, 0]
    geometry = list(struct.unpack("<4H", struct.pack("<Q", fnv(struct.pack("<2f", 4, 5)))))
    upload = epoch + geometry + binding + [2, 0]
    requests = [
        (1, 3, 1, zeros, []), (2, 12, 0, zeros, list(map(ord, "key"))),
        (3, 11, 0, [2, 9, 0, 0], []), (4, 13, 0, zeros, []),
        (5, 10, 0, [3, 0, 1, 0], [65, 0, 0x110101, 1]),
        (6, 6, 0, zeros, []), (7, 0, 0, zeros, []),
        (8, 15, 0, [0, 1, 2, 0], upload),
        (9, 15, 1, [0, 1, 0, 0], epoch + [4]),
        (10, 15, 1, [0, 1, 1, 0], epoch + [5]),
        (11, 15, 2, [0, 1, 2, 0], upload),
        (12, 15, 3, [0, 0, 1, 0], binding + geometry + [33]),
        (13, 15, 3, [0, 0, 1, 0], zeros + geometry + [33]),
    ]
    run, frames = simulate(pen, game, requests, "wait=1 down=ArrowRight")
    assert "rejected=0" in run.stdout and len(frames) == 2, (run.stdout, run.stderr)
    assert all(ev[0] != 13 for ev in frames[0]), frames[0]  # CAP is live-only
    events = frames[1]
    assert (19, 3, 1, 0, 0) in events, events
    answers = {}
    for kind, a, b, c, d in events:
        if kind == 13:
            rid = b or c
            answers[rid] = (a, c if b else 0, d, [])
        if kind == 14:
            assert a == 0 or a == rid
            answers[rid][3].extend((b, c, d))
    def reply(i):
        status, value, length, values = answers[i]
        return status, value, values[:int(length)]
    assert reply(1) == (0, 0, list(map(ord, "en-US"))), answers
    assert reply(2) == (0, 0, list(map(ord, "Fortsätt")))
    assert reply(3) == (0, 2, [])
    assert reply(4) == (0, 3, list(map(ord, "Bell")))
    assert reply(5) == (0, 1, [])
    assert reply(6) == (3, 0, []) and reply(7) == (1, 0, [])
    for i in range(8, 12):
        assert reply(i) == (0, 0, [1, 0, 0]), answers
    assert reply(12) == (0, 0, [3, 0, 0, *binding, *geometry, 1, 0, 42]), answers
    assert reply(13) == (2, 0, [2, 8, 0])
    print("[PASS] live service answers, action mapping, isolated kernel context and batch")

    check_locale(pen, game)

    # Retry with an empty packet. No answer to the otherwise valid
    # request in the rejected packet should appear in that input.
    make_guest(game, [requests[0], (2, 16, 0, zeros, [])],
               second_frame="(local.set $reply (i32.const 16384))")
    rec = game / "invalid.penrec"
    run = subprocess.run([pen, "run", *development_steps(game, 2), "--record-input", rec],
                         text=True, capture_output=True, check=True)
    frames = list(recorded_events(rec))
    assert "rejected=1" in run.stdout and len(frames) == 1, (run.stdout, frames)
    assert not any(e[0] in (13, 14) for e in frames[0]), frames
    print("[PASS] invalid service section rejected before dispatch")

    # A worker whose cleanup traps must never publish an otherwise valid
    # result. The game has its own globals and can still shut down normally.
    make_guest(game, requests, "(if (f32.ne (global.get $delta) (f32.const 0)) (then unreachable)) i32.const 0")
    rec = game / "failure.penrec"
    subprocess.run([pen, "run", game, "--frames", "2", "--record-input", rec],
                   env=dict(os.environ, PEN_KERNELS="1"), check=True, capture_output=True)
    failed = list(recorded_events(rec))[1]
    answer = failed.index((13, 2, 0, 12, 3))
    assert failed[answer + 1] == (14, 0, 2, 11, 0), failed
    make_guest(game, [], "unreachable")
    result = subprocess.run([pen, "run", game, "--frames", "1"], capture_output=True)
    assert result.returncode and b"guest cleanup failed" in result.stderr, result
    with (game / "game.wasm").open("ab") as out:
        out.write(b"\0\x12\x10squid:invocation\x01")
    result = subprocess.run([pen, "run", game, "--frames", "1"], capture_output=True)
    assert result.returncode and b"invalid squid:invocation" in result.stderr, result
    print("[PASS] failed game and kernel cleanup, duplicate invocation section")

    # ABI 3 must enter before the first allocation and leave normally before
    # teardown. A failed leave must propagate all the way to the command.
    wat = game / "services.wat"
    wasm = game / "game.wasm"
    counted = wat.read_text().replace(
        '(func (export "squid:finish_invocation") (result i32) unreachable)',
        """(global $entered (mut i32) (i32.const 0))
        (func (export "squid:ownership_enter")
          (global.set $entered (i32.const 1)))
        (func (export "squid:ownership_leave") (param i32)
          (if (i32.eqz (local.get 0))
            (then (global.set $entered (i32.const 0)))
            (else (if (global.get $entered) (then unreachable))))
          LEAVE)""").replace('i32.const 32768)', '(if (i32.eqz (global.get $entered)) (then unreachable)) i32.const 32768)')
    for leave in ["", "unreachable"]:
        wat.write_text(counted.replace("LEAVE", leave))
        subprocess.run(["wat2wasm", wat, "-o", wasm], check=True)
        with wasm.open("ab") as out:
            out.write(b"\0\x0d\x09squid:abi\x03\0\0")
        result = subprocess.run([pen, "run", game, "--frames", "1"], capture_output=True)
        assert bool(result.returncode) == bool(leave), result
    print("[PASS] ABI 3 ownership enter, leave and teardown")

    # The Rust and browser hosts share this exact digest in
    # crates/pen-runtime/src/simulation/conformance.rs.
    noise = [
        (1, 9, 0, [17, 17, 2024, 5], [0.08, 2.5, 2, 0.5, 0, -8, -8, 1]),
        (2, 9, 1, [0, 0, 99, 7],
         [0.03, 10, 2.1, 0.45, 1, 0, 0, -3.25, 7.5, 12345.678, -98765.4, 0.5, 0.25, -1000, 1000]),
    ]
    _, frames = simulate(pen, game, noise)
    words = bytearray()
    for kind, a, b, c, d in frames[1]:
        if kind == 13:
            words.extend(struct.pack("<IIIfI", 0, int(b), int(a), c, int(d)))
        elif kind == 14:
            words.extend(struct.pack("<IIfff", 1, int(a), b, c, d))
    digest = fnv(words)
    assert digest == 0x25b29823ddf7d625, (hex(digest), frames[1][:4])
    _, frames = simulate(pen, game, [(3, 9, 0, [200, 200, 5, 1], noise[0][4]),
                                    (4, 9, 1, [0, 0, 5, 1], noise[1][4][:-1]),
                                    (5, 9, 3, zeros, [])])
    assert frames[1] == [(13, 2, 3, 0, 0), (13, 2, 4, 0, 0), (13, 3, 5, 0, 0)]
    print(f"[PASS] noise service matches native/browser digest {digest:#018x}")

    # Persist a game preference, player remap and engine setting together.
    # Reload in a fresh process with a different declaration order.
    settings = game / "player" / "data"
    declare = (1, 10, 0, [3, 0, 1, 0], [65, 0, 0x110101, 1])
    bind = (2, 10, 3, [3, 0, 0, 0], [0, 32, 1])
    make_guest(game, [declare, bind, (3, 11, 0, [2, 1.75, 0, 0], [])], preferences=[0.25, 3])
    command = [pen, "run", game, "--data", settings]
    subprocess.run([*command, "--frames", "1"], capture_output=True, check=True)
    assert json.loads((settings / "preferences.json").read_text()) == [0.25, 3]
    assert json.loads((settings / "engine-preferences.json").read_text())["text_scale"] == 1.75
    assert json.loads((settings / "bindings.json").read_text())["actions"][0]["bindings"] == [[0, 32, 1]]
    make_guest(game, [(1, 10, 0, [3, 0, 1, 0], [66]), (2, 10, 0, [7, 0, 1, 0], [65])])
    env = dict(os.environ, PEN_REDUCED_MOTION="on", PEN_COLOR_FILTER="deuteranopia:0.25")
    subprocess.run([*command, "--script", "wait=1 down=Space", "--record-input", rec],
                   env=env, capture_output=True, check=True)
    first, second = recorded_events(rec)
    assert [(ev[1], ev[2]) for ev in first if ev[0] == 10] == [
        (0, 0.25), (1, 3), (64, 2), (65, 0.25), (66, 1.75), (67, 1)]
    assert (19, 7, 1, 0, 0) in second, second
    actions = json.loads((settings / "bindings.json").read_text())["actions"]
    assert "bindings" not in actions[0] and actions[1]["bindings"] == [[0, 32, 1]]
    before = {p: p.read_bytes() for p in settings.iterdir()}
    subprocess.run([*command, "--replay", rec], capture_output=True, check=True)
    assert before == {p: p.read_bytes() for p in settings.iterdir()}
    print("[PASS] saved settings, overrides, remapping by name and read-only replay")

    # Game-issued saves use a version 2 stamp. An existing version 1 file
    # (e.g. a script save) must survive in the backup chain.
    make_guest(game, [], flags=[12])
    slot = settings / "quicksave.bin"
    old = b"GDEVSAVE" + struct.pack("<III", 1, 1, 0)
    slot.write_bytes(old)
    subprocess.run([*command, "--frames", "1"], capture_output=True, check=True)
    latest = slot.read_bytes()
    assert latest[:20] == b"GDEVSAVE" + struct.pack("<III", 2, 1, 0)
    assert struct.unpack_from("<IQ", latest, 28) == (1, fnv(old))
    assert (settings / "backups/quicksave.2.bin").read_bytes() == old
    subprocess.run([*command, "--frames", "9"], capture_output=True, check=True)
    assert struct.unpack_from("<I", slot.read_bytes(), 28)[0] == 8
    for i in range(1, 6):
        backup = settings / f"backups/quicksave.{i}.bin"
        assert backup.exists()
        if i == 1:
            assert slot.read_bytes() == backup.read_bytes()
        else:
            assert struct.unpack_from("<Q", newer, 32)[0] == fnv(backup.read_bytes())
        newer = backup.read_bytes()
    subprocess.run([pen, "inspect", slot], capture_output=True, check=True)
    slot.write_bytes(latest[:28] + struct.pack("<I", 9) + bytes(72))
    assert subprocess.run([pen, "inspect", slot], capture_output=True).returncode
    print("[PASS] stamped player saves, backup rotation and bounded lineage")

    # A recorded scene load and a quickload are replayed in order even on a
    # machine with no player files. Neither may be persisted during replay.
    slot.unlink()
    make_guest(game, [], flags=[12, 13, 14, 15])
    subprocess.run([*command, "--frames", "2", "--record-input", rec], check=True, capture_output=True)
    raw = rec.read_bytes()
    assert struct.unpack_from("<III", raw, 20) == (1, 1, 0)
    count, = struct.unpack_from("<I", raw, 32)
    assert struct.unpack_from("<8I", raw, 36 + 4 * count) == (0, 2, 1, 1, 0, 0, 1, 0)
    assert (settings / "main.scene").read_bytes()[:12] == b"GDEVSAVE\x02\0\0\0"
    fresh = settings / "empty"
    subprocess.run([pen, "run", game, "--data", fresh, "--replay", rec], check=True, capture_output=True)
    assert not fresh.exists()
    print("[PASS] embedded scene and quicksave loads replay without player data")


ONCE = "(if (i32.gt_u (local.get $frames) (i32.const 2)) (then (local.set $reply (i32.const 16384))))"


def worker_recording(pen, game, rec, extra=(), count=12, delay=.02):
    # Act as a small window device, without launching SDL or relying on
    # a particular number of interpreter ticks per second on the CI host.
    import time
    directory = Path(pen).parent
    player = directory / "player-bin"
    cmd = ["bash", directory / "kernel.sh", player, player, "--allow-files", "/", "--allow-env", "*", "--",
           "--window", "--game", game, "--size", "8x8", "--frames", str(count),
           "--data", game / "data", "--record-input", rec, *extra]
    env = dict(os.environ, PEN_KERNEL_WORKERS="3", PEN_KERNELS="1")
    with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env) as proc:
        assert proc.stdout.read(8) == struct.pack("<II", 8, 8)
        while True:
            tag = proc.stdout.read(4)
            if tag == bytes(4):
                break
            if tag == struct.pack("<I", 1):
                time.sleep(delay)
                proc.stdin.write(bytes(4))
                proc.stdin.flush()
            elif tag == struct.pack("<I", 2):
                size = 8*8*4
                assert len(proc.stdout.read(size)) == size
            else:
                raise AssertionError(tag)
        assert proc.wait(timeout=10) == 0
    return list(recorded_events(rec))


def kernel_context(tmp, live_tick=ONCE):
    game = Path(tmp) / "kernel-context"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    epoch = [1, 0, 0, 0]
    binding = [17, 0, 0, 0]
    geometry = list(struct.unpack("<4H", struct.pack("<Q", fnv(struct.pack("<2f", 4, 5)))))
    upload = epoch + geometry + binding + [2, 0]
    requests = [
        (8, 15, 0, [0, 1, 2, 0], upload),
        (9, 15, 1, [0, 1, 0, 0], epoch + [4]),
        (10, 15, 1, [0, 1, 1, 0], epoch + [5]),
        (11, 15, 2, [0, 1, 2, 0], upload),
        (12, 15, 3, [0, 0, 3, 0], binding + geometry + [33, 42, 55]),
    ]
    # This fixture adds the context to the first item of each invocation.
    # All three values change only when three separate slices execute.
    make_guest(game, requests, live_tick=live_tick)
    return game, binding, geometry


def check_worker_slots(pen, tmp):
    game, binding, geometry = kernel_context(tmp)
    if Path(pen).resolve().with_name("pen-guest").is_file():
        # Compiled gameplay skips interpreter translation. Exercise the
        # first local kernel batch, with no external workers to handle it.
        # Compare the interpreter with an explicitly compiled run even on
        # development installations that compile Squid games by default.
        env = dict(os.environ, PEN_KERNEL_WORKERS="0", PEN_KERNELS="1", PEN_WTIME_AOT="0")
        local = game / "local.penrec"
        compiled = game / "compiled.penrec"
        for path, flags in ((local, []), (compiled, ["--aot"])):
            subprocess.run([pen, "run", game, "--frames", "3", "--record-input", path, *flags],
                           env=env, check=True, timeout=30, capture_output=True)
        assert local.read_bytes() == compiled.read_bytes()
        assert (13, 0, 0, 12, 16) in list(recorded_events(compiled))[1]
        print("[PASS] compiled gameplay with a local kernel matches interpreter recording")
    rec = game / "slots.penrec"
    frames = worker_recording(pen, game, rec)
    assert not any(e[0] == 13 for e in frames[0]), frames[0]
    rows = [e for frame in frames for e in frame if e[0] in (13, 14)]
    start = rows.index((13, 0, 0, 12, 16))
    lanes = [v for row in rows[start+1:] for v in row[2:]]
    assert lanes[:16] == [3, 0, 0, *binding, *geometry, 3, 0, 42, 51, 64], rows
    subprocess.run([pen, "run", game, "--size", "8x8", "--replay", rec],
                   env=dict(os.environ, PEN_KERNEL_WORKERS="3"), timeout=15, check=True)
    print("[PASS] isolated kernel slots, shared context, ordered replies and recorded playback")


def check_tail_exchange(pen, tmp):
    # The host's reply to a tail call belongs to the caller's caller. Extra
    # locals separate the wrapper's window from its operands.
    game = Path(tmp) / "tail-exchange"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    wrapper = """(type $host (func (param externref i32) (result i32)))
      (table 1 funcref) (elem (i32.const 0) $exchange)
      (func $wrapper (type $host) (local v128 i64)
        local.get 0 local.get 1 %s)"""
    calls = ("call $exchange", "return_call $exchange", "i32.const 0 return_call_indirect (type $host)")
    packets = []
    for i, call in enumerate(calls):
        make_guest(game, [], clear=(.25, .5, .75), declarations=wrapper % call, exchange="wrapper")
        out = Path(tmp) / f"tail-packets-{i}"
        subprocess.run([pen, "packets", "--frames", "4", "--out", out], cwd=game, check=True, timeout=15)
        packets.append([file.read_bytes() for file in sorted(out.rglob("*")) if file.is_file()])
    assert packets[0] and packets[0] == packets[1] == packets[2]
    print("[PASS] direct and indirect tail calls to the host")


def check_worker_package(pen, tmp):
    # The worker must stop a long batch without cancelling the session,
    # then answer the next batch from a clean instance.
    game = Path(tmp) / "worker-input"
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    (game / "game.json").write_text('{"name":"worker-check"}')
    req = [(i+1, 15, 3, [kid,0,1,0], [17,0,0,0,0,0,0,0,9]) for i,kid in enumerate([1,0])]
    make_guest(game, req, live_tick=ONCE)
    module = (game / "services.wat").read_text().rstrip()[:-1] + """
      (func (export "double_fixed") (param $ptr i32) (result i32)
        (local $i i32) (local $at i32)
        (loop $more
          local.get $ptr local.get $i i32.const 4 i32.mul i32.add local.tee $at
          local.get $at i32.load offset=4 i32.const 2 i32.mul i32.store offset=4
          local.get $i i32.const 1 i32.add local.tee $i
          local.get $ptr i32.load i32.lt_u br_if $more)
        local.get $ptr)
      (func (export "spin_forever") (param i32) (result i32)
        (loop $spin br $spin) unreachable))
    """
    wasm = game / "game.wasm"
    subprocess.run(["wat2wasm", "-", "-o", wasm], input=module, text=True, check=True)
    fixed = bytes([1,5,1,1]) + bytes(8)
    section = b"\x0dsquid:kernels" + bytes([1,128,8,2])
    for name in (b"double_fixed", b"spin_forever"):
        section += bytes([len(name)]) + name + b"\0" + fixed*2 + struct.pack("<QQQ", 0,0,17)
    with wasm.open("ab") as out:
        abi = b"\x09squid:abi\x08\2\x0cdouble_fixed\5\5\x0cspin_forever\5\5\0"
        out.write(bytes([0, len(abi)]) + abi)
        out.write(b"\0\x12\x10squid:invocation\x01")
        out.write(bytes([0, (len(section)&127)|128, len(section)>>7]) + section)
    for bounded in (False, True):
        package = Path(tmp) / ("bounded" if bounded else "ordinary")
        flags = ["--worker-deadlines"] if bounded else []
        subprocess.run([pen, "build", "--game", game, "--out", package, *flags], check=True)
        for cmd in ([pen, "check-workers", package], [package / "play", "check-workers"]):
            result = subprocess.run(cmd, check=True, capture_output=True, timeout=10)
            assert f"worker_deadlines={str(bounded).lower()}, kernels=2" in result.stderr.decode()
    rec = Path(tmp) / "deadline.penrec"
    subprocess.run([pen, "run", package / "game", "--frames", "2", "--record-input", rec],
                   env=dict(os.environ, PEN_KERNELS="1"), check=True, timeout=10)
    events = list(recorded_events(rec))[1]
    failed = events.index((13,2,0,1,3))
    assert events[failed+1] == (14,0,2,14,1), events
    succeeded = events.index((13,0,0,2,14))
    assert events[succeeded+5][3] == 18, events
    # The first job loops forever. Later ticks must proceed while the
    # isolated worker times out. Rewind retires both outstanding results.
    turns = worker_recording(pen, package / "game", rec, count=55)
    replies = [(i, e) for i, frame in enumerate(turns) for e in frame if e[0] in (13, 14)]
    assert replies[0][0] > 1 and replies[1][1] == (14, 0, 2, 14, 1), replies
    assert replies[2][1] == (13, 0, 0, 2, 14) and replies[-1][1][3] == 18, replies
    turns = worker_recording(pen, package / "game", rec, ["--script", "wait=3 rewind=1 resume wait=40"], 44)
    assert len(turns) == 42 and not any(e[0] == 13 for turn in turns for e in turn)
    print("[PASS] nonblocking kernel timeout, recovery and pending replies retired on rewind")
    packed = package / "game/game.wasm"
    original = packed.read_bytes()
    # Truncate the manifest while preserving valid Wasm section framing.
    manifest = bytes([0, (len(section)&127)|128, len(section)>>7]) + section
    short = original.replace(manifest, bytes([0, ((len(section)-1)&127)|128, (len(section)-1)>>7]) + section[:-1], 1)
    for broken in (short, original.replace(b"double_fixed\5\5", b"double_fixed\5\6"),
                   original + manifest):
        assert original != broken
        packed.unlink()  # a package can use the content store
        packed.write_bytes(broken)
        result = subprocess.run([pen, "check-workers", package], capture_output=True, timeout=10)
        assert result.returncode and b"invalid_abi" in result.stderr, result
    print("[PASS] packaged workers, bounded batch timeout and isolated recovery")
