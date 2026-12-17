"""Two packaged UDP players and a late WebSocket spectator on loopback."""
from contextlib import ExitStack
import os
import re
import socket
import subprocess
import time

from netplay import digest, parse
from relay import message, upgrade
from spectate import serve


def check_network(exe, cwd, wine):
    env = dict(os.environ, PEN_STEAM="0", PEN_KERNELS="0", SDL_AUDIODRIVER="dummy", SDL_VIDEODRIVER="dummy")
    for key in ("DISPLAY", "WAYLAND_DISPLAY", "SteamAppId", "SteamGameId"):
        env.pop(key, None)
    total = 360
    players = []
    with ExitStack() as stack:
        def spawn(name, *args):
            log = cwd / (name + ".log")
            output = stack.enter_context(log.open("wb"))
            command = ["wine", str(exe)] if wine else [str(exe)]
            job = stack.enter_context(subprocess.Popen(
                [*command, "--headless", "--size", "160x128", "--data", name, *args],
                cwd=cwd, env=env, stdout=output, stderr=output))
            stack.callback(lambda: job.terminate() if job.poll() is None else None)
            players.append((job, log))

        with socket.socket(type=socket.SOCK_DGRAM) as a, socket.socket(type=socket.SOCK_DGRAM) as b:
            a.bind(("127.0.0.1", 0))
            b.bind(("127.0.0.1", 0))
            addresses = f"127.0.0.1:{a.getsockname()[1]},127.0.0.1:{b.getsockname()[1]}"
        for i, script in enumerate(["down=ArrowRight wait=12 up=ArrowRight",
                                    "wait=6 down=ArrowDown wait=16 up=ArrowDown"]):
            extra = ["--broadcast", "127.0.0.1:0"] if i == 0 else []
            spawn(f"peer-{i}", "--net", f"{i}:{addresses}", "--frames", str(total),
                  "--script", script, "--record-input", f"net-{i}.rec", *extra)
        host, output = players[0]
        deadline = time.monotonic() + 20
        while True:
            text = output.read_text(errors="replace")
            match = re.search(r"streaming to viewers on (ws://127\.0\.0\.1:\d+)", text)
            assert host.poll() is None and time.monotonic() < deadline, text
            if match:
                break
            time.sleep(0.01)
        # A headless netplay session may finish before a third native
        # process starts. Collect its actual PSTR messages over TCP, then
        # feed that stream to the viewer in fragmented WebSocket frames.
        packets = []
        with socket.create_connection(("127.0.0.1", int(match[1].rsplit(":", 1)[1])), 5) as viewer:
            upgrade(viewer)
            while True:
                data = message(viewer)
                assert data[:5] == b"PSTR\x01" and len(packets) < total + 4
                packets.append(data)
                if data == b"PSTR\x01\x03":
                    break
        assert packets[0][5] == 1 and any(packet[5] == 2 for packet in packets)
        with socket.socket() as source:
            source.bind(("127.0.0.1", 0))
            source.listen(1)
            source.settimeout(20)
            spawn("viewer", "--spectate", f"ws://127.0.0.1:{source.getsockname()[1]}/game")
            serve(source, packets)
        hashes = []
        for job, log in players:
            status = job.wait(timeout=45)
            result = log.read_text(errors="replace")
            assert status == 0 and "rejected=0" in result, result
            hashes.append(digest(result))
        assert len(set(hashes)) == 1, hashes
    state, frames, _ = parse(cwd / "net-0.rec")
    assert len(frames) == total and (state, frames) == parse(cwd / "net-1.rec")[:2]
    print(f"[PASS] packaged UDP peers agreed on {total} frames and a WebSocket viewer matched their final packet")
