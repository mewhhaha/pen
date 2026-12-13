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


def packet(lanes):
    raw = struct.pack(f"<I{len(lanes)}f", len(lanes), *lanes)
    return "".join(f"\\{b:02x}" for b in raw)


def make_guest(game, requests, finish="i32.const 0", preferences=(), flags=(), sounds=(), buses=(), voices=(),
               second_frame=""):
    header = [4670534, 1] + [0] * 264
    header[7] = len(sounds)
    header[11] = len(preferences)
    header[163:165] = [len(buses), len(voices)]
    for flag in flags:
        header[flag] = 1
    body = []
    for rid, service, op, numbers, values in requests:
        body.extend([rid, service, op, *numbers, len(values), *values])
    header[161:163] = [len(requests), len(body)]
    source = Path(__file__).with_suffix(".wat").read_text()
    source = source.replace("FINISH", finish).replace("SECOND_LIVE_FRAME", second_frame)
    source = source.replace("HANDSHAKE", packet([4670544, 2, 1, int(14 in flags or 15 in flags)]))
    source = source.replace("STARTUP", packet([2, 4670534, 1] + [0] * 264))
    clips = [lane for sound in sounds for lane in sound]
    mix = [lane for item in (*buses, *voices) for lane in item]
    source = source.replace("FRAME", packet([2, *header, *clips, *preferences, *body, *mix]))
    wat = game / "services.wat"
    wasm = game / "game.wasm"
    wat.write_text(source)
    subprocess.run(["wat2wasm", wat, "-o", wasm], check=True)

    # One fixed-width f32 kernel with a variable-length f32 context.
    fixed = bytes([1, 6, 1, 3]) + bytes(8)
    context = bytes([3, 6, 0]) + bytes(8)
    manifest = (b"\x0dsquid:kernels" + bytes([1, 0x80, 0x08, 1]) +
                b"\x03add\x01" + fixed * 2 + struct.pack("<QQQ", 0, 0, 17) +
                context + b"\x07prepare\x05clear")
    with wasm.open("ab") as out:
        out.write(b"\0\x0d\x09squid:abi\x08\0\0")
        out.write(b"\0\x12\x10squid:invocation\x01")
        out.write(bytes([0, len(manifest)]) + manifest)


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
    print("[PASS] locale selection, list and base fallback, counts, Arabic joining and mixed Hebrew")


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

    run, frames = simulate(pen, game, [requests[0], (2, 16, 0, zeros, [])])
    assert "rejected=2" in run.stdout and not frames[1], (run.stdout, frames)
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
