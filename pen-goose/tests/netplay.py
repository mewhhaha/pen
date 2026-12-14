"""Network peers agree on final input even when they take different rollback paths."""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import re
import signal
import shutil
import socket
import struct
import subprocess
import time

from relay import listening


def parse(path):
    raw = path.read_bytes()
    # The Rust example has a numeric snapshot and no scenes or loads.
    offset = 20 + 4 * struct.unpack_from("<I", raw, 16)[0]
    assert raw[offset:offset+8] == bytes(8)
    offset += 8
    start = raw[:offset]
    frames, restored = [], []
    while offset < len(raw):
        count = struct.unpack_from("<I", raw, offset)[0]
        end = offset + 4 + count * 4
        flags, loads = struct.unpack_from("<II", raw, end)
        assert not loads
        if flags:
            restored.append(len(frames))
        frames.append(raw[offset+4:end])
        offset = end + 8
    assert offset == len(raw)
    return start, frames, restored


def digest(summary):
    return re.search(r"fnv1a=[a-f0-9]{16}", summary)[0]


def peer(pen, game, spec, record, frames, *args):
    return subprocess.Popen([pen, "run", "--game", game, "--net", spec, "--frames", str(frames),
                             "--record-input", record, *args],
                            text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)


def delayed(pen, game, work, delay):
    # Drive a peer with a controlled release of game events. The last
    # input arrives after the final tick, exercising end-of-run correction.
    record = work / f"udp-{delay}.penrec"
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as other:
        other.bind(("127.0.0.1", 0))
        other.settimeout(0.1)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as local:
            local.bind(("127.0.0.1", 0))
            target = local.getsockname()
        spec = f"0:127.0.0.1:{target[1]},127.0.0.1:{other.getsockname()[1]}"
        with peer(pen, game, spec, record, 60) as host:
            try:
                limit = time.monotonic() + 15
                while host.poll() is None and time.monotonic() < limit:
                    try:
                        packet, addr = other.recvfrom(65536)
                    except TimeoutError:
                        continue
                    assert addr == target and packet[:5] == b"PNET\x01"
                    kind = packet[5]
                    if kind == 1:
                        hello = bytearray(packet)
                        hello[10] = 1
                        hello[42:] = struct.pack("<I", 3)
                        other.sendto(hello, addr)
                    elif kind == 2:
                        frame = struct.unpack_from("<I", packet, 11)[0]
                        first = struct.unpack_from("<I", packet, 43)[0]
                        ack = first + packet[47]
                        if delay and frame < 8:
                            continue
                        # Input through frame 51 lets a peer predict up to
                        # 59. Withhold the final events until it gets there.
                        end = 52 if delay and frame < 60 else 60
                        reply = packet[:10] + struct.pack("<B6IQIB", 1, frame, ack, 0, 0, 0, 0, 0, 2, end-2)
                        for i in range(2, end):
                            if i in (2, 52):
                                reply += struct.pack("<H5f", 1, 1, 1114371, 0, 0, 0)
                            elif i == 22:
                                reply += struct.pack("<H5f", 1, 2, 1114371, 0, 0, 0)
                            else:
                                reply += bytes(2)
                        other.sendto(reply, addr)
                    elif kind == 4:
                        break
                out, errors = host.communicate(timeout=5)
                assert host.returncode == 0, (out, errors)
            finally:
                if host.poll() is None:
                    os.killpg(host.pid, signal.SIGTERM)
    start, frames, markers = parse(record)
    assert len(frames) == 60 and (not delay or markers == [2, 52]), (markers, errors)
    replay = subprocess.check_output([pen, "run", "--game", game, "--replay", record], text=True)
    assert digest(out) == digest(replay)
    return start, frames, digest(out)


def check_netplay(pen, game, tmp):
    work = Path(tmp) / "peers"
    work.mkdir()
    bundle = work / "game"
    shutil.copytree(game, bundle)
    manifest = bundle / "game.json"
    manifest.write_text(json.dumps({**json.loads(manifest.read_text()), "players": 2}))
    immediate = delayed(pen, bundle, work, False)
    late = delayed(pen, bundle, work, True)
    assert immediate == late
    print("[PASS] UDP predictions, two late corrections, replay and matching final session")

    # Real TCP transport, with different viewport sizes and runtime backends.
    player_data = [work / "host", work / "guest"]
    for folder in player_data:
        folder.mkdir()
    save = player_data[0] / "quicksave.bin"
    subprocess.run([pen, "run", "--game", bundle, "--script", f"down=ArrowLeft wait=6 save={save}"],
                   check=True, capture_output=True)
    with listening(pen) as (address, port), ExitStack() as stack:
        jobs = []
        for i in range(2):
            spec = f"relay:{i}/2@{address}:{port}/room#17"
            args = ["--data", player_data[i], "--size", "320x240" if i == 0 else "640x480",
                    "--script", "down=ArrowRight wait=12 up=ArrowRight" if i == 0 else
                    "wait=6 down=ArrowDown wait=16 up=ArrowDown"]
            if i and Path(pen).with_name("pen-guest").is_file():
                args.append("--aot")
            job = stack.enter_context(peer(pen, bundle, spec, work / f"{i}.penrec", 150, *args))
            stack.callback(lambda child: os.killpg(child.pid, signal.SIGTERM) if child.poll() is None else None, job)
            jobs.append(job)
        results = [job.communicate(timeout=30) for job in jobs]
        assert all(job.returncode == 0 for job in jobs), results
        assert "playing from the host's moment" in results[1][1], results
        assert digest(results[0][0]) == digest(results[1][0]), results
        snapshots, frames, _ = parse(work / "0.penrec")
        assert (snapshots, frames) == parse(work / "1.penrec")[:2] and len(frames) == 150
        assert struct.unpack_from("<ff", frames[0], 4) == (320, 240)
        assert struct.unpack_from("<5f", frames[0], 20) == (26, 0, 0, 0, 0)
        assert struct.unpack_from("<5f", frames[0], 40) == (26, 1, 0, 0, 0)
    print("[PASS] TCP relay peers agree on host checkpoint, player order, host viewport, merged inputs and final packet")
