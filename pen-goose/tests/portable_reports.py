"""Consented report delivery from an exported player to a loopback receiver."""
import json
import os
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import time


def check_reports(exe, fixture, cwd, wine):
    received = []
    route = "/reports?part=[1-3]"

    class Receiver(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            body = self.rfile.read(int(self.headers["Content-Length"]))
            received.append((self.path, self.headers["X-Pen-Report"], self.headers["X-Pen-Game"],
                             self.headers["Content-Type"], body))
            code = 200
            if body == b"second":
                if len(received) == 2:
                    code = 503
                else:
                    # Revoke while that request is in flight. The next
                    # file must still be there when the worker finishes.
                    consent.write_text('{"crashes":false}')
            self.send_response(code)
            self.end_headers()

    with tempfile.TemporaryDirectory(dir=cwd) as temp, HTTPServer(("127.0.0.1", 0), Receiver) as server:
        root = Path(temp)
        game = root / "test game"
        shutil.copytree(fixture, game)
        title = json.loads((game / "game.json").read_text())["name"]
        endpoint = f"http://127.0.0.1:{server.server_port}{route}"
        (game / "reports.json").write_text(json.dumps({"endpoint": endpoint}))
        queue = root / "my data/reports/queue"
        queue.mkdir(parents=True)
        consent = queue.parent / "consent.json"
        consent.write_text('{"crashes":true}')
        first, second, third = (queue / f"crash-{i:020}-1.txt" for i in [1, 2, 3])
        first.write_bytes(b"first\n\n")
        second.write_bytes(b"second")
        third.write_bytes(b"third")
        perf = queue / "performance-00000000000000000004-1.json"
        perf.write_bytes(b'{"frames":7}')
        command = ["wine", str(exe)] if wine else [str(exe)]

        def play(*args, enabled=True, diagnostic=False):
            env = dict(os.environ, PEN_STEAM="0", PEN_KERNELS="0", PEN_REPORTS="on" if enabled else "off",
                       PEN_CRASH_TEST="2" if diagnostic else "0", NO_PROXY="127.0.0.1", no_proxy="127.0.0.1")
            for key in ("DISPLAY", "WAYLAND_DISPLAY", "SteamAppId", "SteamGameId"):
                env.pop(key, None)
            log = root / f"game-{time.monotonic_ns()}.log"
            with log.open("wb") as stream:
                job = subprocess.run([*command, "--headless", "--game", "test game", "--size", "80x64",
                                      "--data", "my data", "--frames", "3", *args],
                                     cwd=root, env=env, stdout=stream, stderr=stream, timeout=30)
            assert job.returncode == (101 if diagnostic else 0), log.read_bytes()
            return log

        def wait_until(done, log):
            limit = time.monotonic() + 10
            while not done():
                assert time.monotonic() < limit, (received, log.read_bytes(), list(queue.iterdir()))
                time.sleep(0.01)

        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            play("--record-input", "session.rec", enabled=False)
            play("--replay", "session.rec")
            consent.write_text('{"crashes":true,"crashes":true}')
            play()
            assert not received and first.exists()
            consent.write_text('{"crashes":true}')
            log = play()
            wait_until(lambda: b"delivery stopped" in log.read_bytes(), log)
            assert not first.exists() and second.exists() and third.exists() and perf.exists()
            log = play()
            wait_until(lambda: not second.exists(), log)
            assert third.exists() and perf.exists()
            consent.write_text('{"performance":true}')
            log = play()
            wait_until(lambda: not perf.exists(), log)
            # A summary queued during this run was outside the startup snapshot.
            (summary,) = queue.glob("performance-*.json")
            assert json.loads(summary.read_text())["frames"] == 3
            assert third.exists()
            crash = (route, "crash", title, "text/plain; charset=utf-8")
            assert received == [(*crash, b"first\n\n"), (*crash, b"second"), (*crash, b"second"),
                                (route, "performance", title, "application/json", b'{"frames":7}')], received
            consent.write_text('{"crashes":true}')
            play(enabled=False, diagnostic=True)
            assert len(list(queue.glob("crash-*.txt"))) == 2
            assert any("PEN_CRASH_TEST" in p.read_text() for p in (root / "my data/crashes").glob("*.txt"))
        finally:
            server.shutdown()
            thread.join()
    print("[PASS] packaged reports, consent changes, failed delivery, snapshot, replay and crash retention")
