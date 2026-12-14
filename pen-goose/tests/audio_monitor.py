"""Compare live meters with the actual PCM delivered to the desktop device."""

import math
import struct
import subprocess
import time

from audio import PLAYER, audio_blocks, frame, tone
from mesh import make_frames
from remote_tools import paused_game


def monitor_game(game):
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    play = frame(synths=[tone(2, 1)])
    make_frames(game, play, play, play, startup=play, save_clock=True)


def check_monitor_pcm(tmp):
    # Drive a console in the player with a simulated device, no SDL window.
    game = tmp / "monitor pcm"
    monitor_game(game)
    tools = game / ".pen/runtime"
    tools.mkdir(parents=True)

    def controls(*changes):
        p = frame()
        p[161:163] = [len(changes), 8 * len(changes)]
        for op, bus, on in changes:
            p.extend([op, 5, op, bus, on, 0, 0, 0])
        return p

    # Hold the bus silent on the first frame, then solo an unused bus,
    # and finally let the live source glide back into the mix.
    make_frames(
        tools, controls((35, 1, 1)), controls((35, 1, 0), (36, 2, 1)), controls((36, 2, 0)), save_clock=True
    )
    (tools / "game.wasm").rename(tools / "devtools.wasm")
    cmd = [
        PLAYER,
        "--allow-files",
        game,
        "--",
        "--window",
        "--game",
        game,
        "--data",
        game / "data",
        "--overlay",
        "--size",
        "8x8",
        "--frames",
        "6",
    ]
    result = subprocess.run(
        cmd, input=struct.pack("<I", 512) + bytes(6 * 4), capture_output=True, timeout=30, check=False
    )
    assert result.returncode == 0, result.stderr
    wire = result.stdout
    assert struct.unpack_from("<3I", wire) == (8, 8, 11)
    pos = 12
    blocks = []
    for _ in range(6):
        assert struct.unpack_from("<II", wire, pos) == (1, 2)
        pos += 8 + 8 * 8 * 4
        blocks.append(struct.unpack_from("<1600f", wire, pos))
        pos += 6400
    assert wire[pos:] == bytes(4)
    assert not any(blocks[0] + blocks[1])
    assert max(map(abs, blocks[2])) > 0.1 and max(map(abs, blocks[-1])) > 0.2
    print("[PASS] console mute and solo reach the live PCM output")


def check_monitor(pen, tmp, *mode):
    game = tmp / "monitor"
    monitor_game(game)
    with paused_game(pen, game, *mode, "--audio-buffer", "900", desktop=True) as request:

        def position():
            return int(dict(row.split() for row in request("frame").splitlines())["position"])

        def advance(n):
            target = position() + n
            assert request("step", n) == "ok 0"
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                time.sleep(0.06)
                if position() == target:
                    return
            raise AssertionError((target, position()))

        def audio():
            v = list(map(float, request("audio").split(": ")[1].split()))
            assert len(v) == 7 + 5 * 16 and v[:7] == [-1, 48000, 1024, 1, 0, 0, 16], v
            return [v[i : i + 5] for i in range(7, len(v), 5)]

        advance(2)
        start = position()
        audio()
        assert audio()[0] == [0, 0, 0, 0, 1]
        advance(4)
        levels = audio()
        # The mixer meters complete 128-frame quanta before device clamping.
        pcm = [x for block in audio_blocks(game, start + 5) for x in block]
        offset = ((start * 800 + 127) // 128) * 128 * 2
        samples = pcm[offset : offset + 6400]
        channels = [samples[0::2], samples[1::2]]
        expected = [max(map(abs, ch)) for ch in channels] + [
            math.sqrt(math.fsum(x * x for x in ch) / len(ch)) for ch in channels
        ]
        for bus in levels[:2]:
            assert bus[4] == 1 and all(abs(x - y) < 0.000002 for x, y in zip(bus[:4], expected, strict=True)), (
                bus,
                expected,
            )
        assert request("mute", 16, 1, fail=True) == "failed"
        assert request("mute", 1, 1) == "ok 0"
        advance(18)
        assert audio()[1][4] == 3
        advance(2)
        assert audio()[0][0] < 1e-5
        request("mute", 1, 0)
        request("solo", 2, 1)
        advance(3)
        levels = audio()
        assert levels[2][4] == 4 and levels[0][0] < 1e-5
        request("solo", 1, 1)
        advance(4)
        levels = audio()
        assert levels[1][4] == 5 and levels[0][0] > 0.1
    with paused_game(pen, game, *mode, "--mute", desktop=True) as request:
        assert request("audio", fail=True) == "unavailable"
    print("[PASS] live peak and RMS match PCM, meter reset, 16 buses, mute, solo and disabled output", *mode)
