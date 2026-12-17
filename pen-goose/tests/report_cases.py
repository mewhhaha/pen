"""Package report consent, queue and replay behavior."""

import json
import os
import subprocess
from pathlib import Path

from mesh import scene_packet
from remote_tools import counter_guest
from services import frame_header, recorded_events


def make_report_guest(game, consent=2, *, failure=False):
    header = scene_packet(lambda *_: frame_header(), 1)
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
    check_delivery(package)


def check_delivery(package):
    # This game never changes consent during a run. Stand in for curl so
    # delivery and retries are entirely local, even on an online builder.
    game = package / "sender"
    counter_guest(game)
    (game / "game.json").write_text('{"name":"delivery-fixture"}')
    endpoint = "http://127.0.0.1:1/test?part=[1-3]"
    (game / "reports.json").write_text(json.dumps({"endpoint": endpoint}))
    queue = package / "send data/reports/queue"
    queue.mkdir(parents=True)
    consent = queue.parent / "consent.json"
    consent.write_text('{"crashes": true}')
    first = queue / "crash-00000000000000000001-10.txt"
    failed = queue / "crash-00000000000000000003-10.txt"
    later = queue / "crash-00000000000000000004-10.txt"
    held = queue / "performance-00000000000000000002-10.json"
    first.write_text("first\n\n")
    failed.write_text("second")
    later.write_text("third")
    held.write_text('{"frames":7}')
    posted = package / "requests.jsonl"
    mock = package / "curl"
    mock.write_text("""#!/usr/bin/env python3
import sys, json, os
args=sys.argv[1:]
assert args[0]=='-q' and '--globoff' in args
assert args[args.index('--data-binary')+1]=='@-'
headers=[args[i+1] for i,a in enumerate(args) if a=='--header']
body=sys.stdin.read()
with open('requests.jsonl','a') as log:
    print(json.dumps([args[-1],headers,body]),file=log)
sys.exit(int(body=='second' and os.environ.get('FAIL_POST')=='1'))
""")
    mock.chmod(0o755)

    def deliver(*args, enabled=True, fail=False):
        env = dict(
            os.environ,
            PATH=str(package) + os.pathsep + os.environ["PATH"],
            PEN_REPORTS="on" if enabled else "off",
            FAIL_POST=str(int(fail)),
        )
        subprocess.run(
            ["./play", "--game", "sender", "--data", "send data", "--headless", "--frames", "3", *args],
            env=env,
            cwd=package,
            check=True,
            timeout=10,
            capture_output=True,
        )

    deliver("--record-input", "delivery.penrec", enabled=False)
    deliver("--replay", "delivery.penrec")
    assert not posted.exists() and first.exists()
    consent.write_text('{"crashes": true,"crashes": false}')
    deliver()
    assert not posted.exists() and first.exists()
    consent.write_text('{"crashes": true}')
    deliver(fail=True)
    assert not first.exists() and failed.exists() and later.exists() and held.exists()
    consent.write_text('{"performance": true}')
    deliver()
    assert not held.exists() and later.exists()
    # Only the queue at launch is eligible. This run's new report waits.
    (generated,) = queue.glob("performance-*.json")
    payload = generated.read_text()
    assert json.loads(payload)["frames"] == 3
    consent.write_text('{"crashes": true,"performance": true}')
    deliver()
    (remaining,) = queue.iterdir()
    assert remaining.name.startswith("performance-") and remaining != generated
    requests = [json.loads(line) for line in posted.read_text().splitlines()]
    assert [r[2] for r in requests] == ["first\n\n", "second", '{"frames":7}', "second", "third", payload], (
        requests
    )
    for i, (url, headers, _) in enumerate(requests):
        kind, mime = (
            ("performance", "application/json") if i in (2, 5) else ("crash", "text/plain; charset=utf-8")
        )
        assert url == endpoint and headers == [
            f"Content-Type: {mime}",
            f"X-Pen-Report: {kind}",
            "X-Pen-Game: delivery-fixture",
        ]
    print("[PASS] package delivery, disabled transport, consent filtering, failed POST and ordered retry")
