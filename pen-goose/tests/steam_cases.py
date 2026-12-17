"""Native Steamworks reference guests and recorded service answers for the local SDK fixture."""
import struct
from services import make_guest, recorded_events

ITEM = str(2**64 - 2)
CASES = [
    (8, 0, "", 0, 1),
    (0, 0, "A", 0, 1), (1, 0, "A", 0, 0), (0, 0, "B", 2, 0),
    (2, 12, "score", 0, 12), (4, -3, "score", 0, 9),
    (2, 1.5, "score", 2, 0), (5, 0, "score", 0, 9),
    (3, 5.25, "speed", 0, 5.25), (5, 0, "speed", 0, 5.25),
    (6, 2, "λ🙂東京", 0, 0), (7, 0, "", 0, 0),
    (5, 0, "score\0extra", 2, 0), (9, 0, "Play", 0, 2), (99, 0, "", 3, 0),
    (11, 0, "", 0, 1), (10, 0, "Jump", 0, 0), (10, 0, "Move", 0, 0),
]


def steam_guest(game):
    requests = [(i, 0, op, [arg, 0, 0, 0], list(map(ord, text)))
                for i, (op, arg, text, _, _) in enumerate(CASES, 1)]
    for slot, name in enumerate(("Jump", "Move.x", "Move.y")):
        requests.append((30+slot, 10, 0, [slot, int(slot != 0), len(name), 0], list(map(ord, name))))
    make_guest(game, requests)


def steam_answers(rec, calls, enabled):
    frames = list(recorded_events(rec))
    replies = [e for e in frames[1] if e[0] == 13 and e[2] < 30]
    expected = [(13, status if enabled else 1, i, value if enabled else 0, 5 if enabled and op == 10 else 0)
                for i, (op, _, _, status, value) in enumerate(CASES, 1)]
    assert replies == expected, replies
    if enabled:
        assert any(e[0] == 7 for e in frames[0]), frames[0]
        assert calls[:3] == ["init", "dispatch", "free"], calls
        assert calls.count("store") == 3 and calls[-2:] == ["input shutdown", "shutdown"], calls
        assert [e for e in frames[1] if e[0] == 19] == [
            (19, 0, 1, 2, 0), (19, 1, 0.625, 2, 0), (19, 2, -0.75, 2, 0)
        ], frames[1]
        assert [e for e in frames[2] if e[0] == 19] == [(19, i, 0, 2, 0) for i in range(3)]
        for rid, glyph in [(17, "A.png"), (18, "軸.png")]:
            data = [v for e in frames[1] if e[:2] == (14, rid) for v in e[2:]]
            assert data[:5] == list(map(ord, glyph)), data
    else:
        assert calls == ["init"], calls


def workshop_guest(game):
    item = ITEM
    requests = [
        (12, 2, 0, " 新\0 "), (12, 3, 1, "123\n Level "),
        (13, 0, 0, ""), (14, 0, 0, item), (15, 0, 0, "404"),
        (16, 0, 0, item), (16, 0, 0, "33"), (16, 0, 0, "77"),
        (14, 0, 0, str(2**64)), (12, 1, 0, "x" * 129),
    ]
    # Submit once. Subsequent frames return the empty startup packet.
    make_guest(game, [(i, 0, op, [a, b, 0, 0], list(map(ord, text)))
                      for i, (op, a, b, text) in enumerate(requests, 1)],
               live_tick="(if (i32.ge_u (local.get $frames) (i32.const 3)) "
                         "(then (local.set $reply (i32.const 16384))))")


def workshop_scenes(tmp):
    data = tmp / "workshop-data"
    data.mkdir(exist_ok=True)

    def save(lane):
        return struct.pack("<8sIIIf", b"GDEVSAVE", 1, 1, 1, lane)

    original = save(12.5)
    installed = save(8.25)
    scene = data / "main.scene"
    scene.write_bytes(original)
    for name, payload in [("valid", installed), ("bad", save(float("nan")))]:
        (tmp / name).mkdir(exist_ok=True)
        (tmp / name / "main.scene").write_bytes(payload)
    return data, scene, original, installed


def workshop_answers(rec, calls, scene, installed):
    item = ITEM
    frames = list(recorded_events(rec))
    answers = [e for rows in frames for e in rows if e[0] == 13]
    assert sorted(answers, key=lambda e: e[2]) == [
        (13, 0, 1, 1, 20), (13, 0, 2, 0, 3), (13, 0, 3, 1, 20),
        (13, 0, 4, 0, 0), (13, 2, 5, 0, 0), (13, 0, 6, 0, 20),
        (13, 2, 7, 0, 0), (13, 2, 8, 0, 0), (13, 2, 9, 0, 0), (13, 2, 10, 0, 0)
    ], answers
    assert (13, 0, 1, 1, 20) in frames[2] and (13, 0, 2, 0, 3) in frames[1]
    for rid, text in [(1, item), (2, "123"), (3, item), (6, item)]:
        points = [v for rows in frames for e in rows if e[:2] == (14, rid) for v in e[2:]]
        assert points[:len(text)] == list(map(ord, text)), points
    assert scene.read_bytes() == installed
    assert calls.count("create") == 1 and calls.count("submit") == calls.count("download") == 2, calls
