"""Package report consent, queue and replay behavior."""

import json
import os
import subprocess
from pathlib import Path

from mesh import scene_packet
from remote_tools import counter_guest
from services import recorded_events


def make_report_guest(game, consent=2, *, failure=False):
    header = scene_packet(lambda *_: [4670534, 1] + [0] * 264, 1)
    for i in [20, 25, 30, 35, 46, 51, 67, 69, 198, 200, *range(205, 211)]:
        header[i] = 1
    header[36] = header[41] = 0.25
    requests = [(0, 0), (1, consent), (1, 4), (0, 0), (2, 0), (3, 0)]
    header[161:163] = [len(requests), 8 * len(requests)]
    for i, (op, value) in enumerate(requests):
        header.extend([i + 1, 14, op, value, 0, 0, 0, 0])
    trap = "(if (f32.eq (f32.load (i32.const 4132)) (f32.const 4)) (then unreachable))"
    counter_guest(game, frame=header, on_frame=trap if failure else "")
    (game / "game.json").write_text('{"name":"reports-fixture","title":"Reports"}')
    (game / "reports.json").write_text('{"endpoint":"http://127.0.0.1:1/test"}')


def replies(rec):
    return [tuple(map(int, row[1:4])) for row in list(recorded_events(rec))[1] if row[0] == 13]


def check_reports(pen, tmp):
    game = Path(tmp) / "reports-input"
    package = Path(tmp) / "report package"
    make_report_guest(game)
    env = dict(os.environ, PEN_REPORTS="off")
    subprocess.run([pen, "build", "--game", game, "--out", package], env=env, check=True)
    data = package / "data/reports"
    queue = data / "queue"
    queue.mkdir(parents=True, exist_ok=True)
    (queue / "other.txt").write_text("leave this alone")
    for n in range(20):
        kind = "performance" if n % 2 else "crash"
        (queue / f"{kind}-{n:020d}.txt").touch()

    def play(*args):
        subprocess.run(
            [package / "play", "--headless", "--size", "320x240", "--frames", "3", *args],
            env=env,
            cwd=package,
            check=True,
            timeout=10,
        )

    play("--record-input", "live.penrec")
    assert replies(package / "live.penrec") == [
        (0, 1, 0),
        (0, 2, 2),
        (2, 3, 0),
        (0, 4, 2),
        (0, 5, 20),
        (3, 6, 0),
    ]
    consent = data / "consent.json"
    assert json.loads(consent.read_text()) == {"crashes": False, "performance": True}
    assert len(list(queue.iterdir())) == 21 and not (queue / "crash-00000000000000000000.txt").exists()
    assert (queue / "other.txt").read_text() == "leave this alone"
    (report,) = queue.glob("performance-*.json")
    payload = json.loads(report.read_text())
    assert payload["frames"] == 3 and payload["game"] == "reports-fixture"
    times = payload["frame_ms"]
    assert 0 < times["median"] <= times["p95"] <= times["p99"] <= times["worst"]
    consent.unlink()
    files = set(queue.iterdir())
    play("--replay", "live.penrec")
    assert not consent.exists() and set(queue.iterdir()) == files

    # An invalid endpoint disables the entire service, including consent writes.
    (package / "game/reports.json").write_text('{"endpoint":"http://localhost.invalid/"}')
    play("--record-input", "invalid.penrec")
    assert replies(package / "invalid.penrec") == [(1, i, 0) for i in range(1, 7)]
    assert not consent.exists() and set(queue.iterdir()) == files
    print("[PASS] package reporting, queue retention, consent and replay")

    # A stopped game still counts the failed step. Crashes are kept locally
    # regardless of consent. Only agreed kinds enter the upload queue.
    for mask, diagnostic in [(3, False), (2, False), (1, True)]:
        source = Path(tmp) / f"crash-{mask}"
        make_report_guest(source, mask, failure=not diagnostic)
        source.rename(package / f"game-{mask}")
        dest = package / f"data-{mask}"
        local = dest / "crashes"
        local.mkdir(parents=True)
        for day in range(1, 21):
            (local / f"crash-202001{day:02d}T000000Z-1.txt").touch()
        (local / "notes.txt").touch()
        result = subprocess.run(
            [
                package / "play",
                "--game",
                f"game-{mask}",
                "--headless",
                "--data",
                dest.name,
                "--frames",
                "5",
                "--size",
                "320x240",
            ],
            check=False,
            env=dict(env, PEN_CRASH_TEST="2" if diagnostic else "0"),
            cwd=package,
            timeout=10,
            capture_output=True,
            text=True,
        )
        assert result.returncode == (101 if diagnostic else 1), result
        assert len(list(local.glob("crash-*.txt"))) == 20
        assert not (local / "crash-20200101T000000Z-1.txt").exists() and (local / "notes.txt").exists()
        (current,) = (p.read_text() for p in local.glob("crash-*.txt") if p.stat().st_size)
        assert (
            ("crashed: PEN_CRASH_TEST:" in current and "frames: 2;" in current)
            if diagnostic
            else ("unreachable" in current and "frames: 3;" in current)
        ), current
        queued = dest / "reports/queue"
        assert len(list(queued.glob("crash-*.txt"))) == (mask & 1)
        if not diagnostic:
            (summary,) = queued.glob("performance-*.json")
            assert json.loads(summary.read_text())["frames"] == 3
        else:
            assert not list(queued.glob("performance-*"))
    print("[PASS] package failure diagnostics, crash retention, opt-in and failed frame counts")
