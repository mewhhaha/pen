"""Verify the guest probe through the public dev tools socket."""

from services import frame_header
from mesh import scene_packet
from remote_tools import counter_guest, paused_game


def probe_guest(game):
    frame = scene_packet(lambda *_: frame_header(), 1)
    for i in [20, 25, 30, 35, 46, 51, 67, 69, 198, 200, *range(205, 211)]:
        frame[i] = 1
    frame[36] = frame[41] = 0.25
    counter_guest(
        game,
        frame=frame,
        declarations="""
        (global $ticks (export "squid:tîcks") (mut i32) (i32.const 0))
        (global (export "squid:wide") i64 (i64.const 0x1fedcba98))
        (global (export "squid:float") f32 (f32.const 1))
        (global (export "private") i32 (i32.const 5))
        (func $spin (local $i i32)
          (local.set $i (i32.const 1200000))
          (loop $again
            (br_if $again (local.tee $i (i32.sub (local.get $i) (i32.const 1))))))
        (func $tick
          (call $spin)
          (if (i32.eq (memory.size) (i32.const 2)) (then (drop (memory.grow (i32.const 1)))))
          (global.set $ticks (i32.add (global.get $ticks) (i32.const 1))))
        """,
        on_frame="(call $tick)",
    )


def memory(query):
    header, data = query("memory").split(":")
    assert header == "ok 6", header
    lanes = iter(map(int, data.split()))
    used, peak = next(lanes), next(lanes)
    counts = {}
    for length in lanes:
        name = "".join(chr(next(lanes)) for _ in range(length))
        counts[name] = next(lanes) << 24 | next(lanes)
    assert counts["calls into the guest"] == counts["calls that failed"] == 0
    return used, peak, counts


def check_probe(pen, game, *mode):
    probe_guest(game)
    with paused_game(pen, game, *mode) as query:
        _, _, before = memory(query)
        assert before["wide"] == before["tîcks"] == 0
        assert query("step") == "ok 0"
        used, peak, counts = memory(query)
        assert used == peak == 3 * 65536
        assert int(dict(line.split() for line in query().splitlines())["memory"]) == used
        assert counts["tîcks"] > 0 and counts["wide"] == 0xFEDCBA98 and counts["float"] == 0, counts
        assert counts["calls to the host"] > before["calls to the host"]
        assert query("step") == "ok 0"
        _, _, later = memory(query)
        assert later["tîcks"] == counts["tîcks"] + 1
        assert memory(query)[2] == later
        assert query("flame") == "ok 0"
        assert query("profile", "0.5", fail=True) == "failed"
        if "--aot" in mode:
            assert query("profile", 1, fail=True) == "unavailable"
        else:
            assert query("profile", 1) == "ok 0: 0 1"
            # Waiting in the suspended exchange is not guest execution.
            assert query("profile", 3) == "ok 0: 0 1"
            assert query("step") == "ok 0"
            header, data = query("profile", 0).split(":")
            samples, running = map(int, data.split())
            assert samples > 0 and not running and header == f"ok {samples}"
            check_flame(query("flame"), samples)
            assert query("step") == "ok 0"
            assert query("profile", 3) == f"ok {samples}: {samples} 0"
            assert query("profile", 2) == "ok 0: 0 0"
            assert query("flame") == "ok 0: 0"
    print("[PASS] guest memory, exported counters and profiling", *mode)


def check_flame(answer, samples):
    header, data = answer.split(":")
    assert header == f"ok {samples}"
    lanes = iter(map(int, data.split()))

    def symbol():
        return "".join(chr(next(lanes)) for _ in range(next(lanes)))

    hot = [(next(lanes), next(lanes), symbol()) for _ in range(next(lanes))]
    assert sum(count for _, count, _ in hot) == samples
    assert hot == sorted(hot, key=lambda row: (-row[1], row[0]))
    nodes = {}
    for depth in lanes:
        index, first, total, own = (next(lanes) for _ in range(4))
        nodes[symbol()] = (depth, index, first, total, own)
        assert 0 <= own <= total and first + total <= samples
    assert nodes["pen:main"][:4] == (0, 4, 0, samples), nodes
    assert nodes["tick"][:2] == (1, 2), nodes
    assert nodes["spin"][:2] == (2, 1), nodes
    assert nodes["spin"][3] == nodes["spin"][4] > 0
    assert (1, nodes["spin"][4], "spin") in hot
