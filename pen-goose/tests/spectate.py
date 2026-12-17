"""Live game streams, checkpoint replacement and packaged spectator playback."""
from base64 import b64encode
from hashlib import sha1
from pathlib import Path
import re
import select
import socket
import struct
import subprocess

from relay import message, upgrade


def serve(sock, packets):
    with sock.accept()[0] as peer:
        peer.settimeout(10)
        header = bytearray()
        while not header.endswith(b"\r\n\r\n"):
            block = peer.recv(4096)
            assert block and len(header) < 16384
            header.extend(block)
        assert header.startswith(b"GET /game HTTP/1.1")
        key = re.search(rb"Sec-WebSocket-Key: ([^\r]+)", header)[1]
        accept = b64encode(sha1(key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest())
        peer.sendall(b"HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n"
                     b"Upgrade: websocket\r\nSec-WebSocket-Accept: " + accept + b"\r\n\r\n")
        for data in packets:
            # Fragment the message and split the extended length header.
            peer.sendall(b"\x02\x03" + data[:3])
            size = len(data) - 3
            if size < 126:
                peer.sendall(bytes([128, size]))
            else:
                peer.sendall(bytes([128, 126]))
                peer.sendall(struct.pack(">H", size))
            peer.sendall(data[3:])


def receive_stream(command, packets):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        sock.listen()
        sock.settimeout(15)
        url = f"ws://127.0.0.1:{sock.getsockname()[1]}/game"
        with subprocess.Popen([*command, "--spectate", url], stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True) as viewer:
            try:
                serve(sock, packets)
                stdout, stderr = viewer.communicate(timeout=20)
                return viewer.returncode, stdout, stderr
            finally:
                if viewer.poll() is None:
                    viewer.terminate()


def check_spectate(pen, game, tmp):
    work = Path(tmp) / "netplay"
    work.mkdir()
    build = work / "package"
    subprocess.run([pen, "build", "--network", "--game", game, "--out", build], check=True)
    play = [build / "play", "--headless"]
    live = subprocess.run([*play, "--frames", "2", "--record-input", "live.penrec"],
                          capture_output=True, check=True, text=True)
    recorded = (build / "live.penrec").read_bytes()
    # The example has no edit history or loads. Send its moment, two
    # input frames and a reset to an earlier position in the same stream.
    at = 20 + 4 * struct.unpack_from("<I", recorded, 16)[0]
    assert recorded[at:at+8] == bytes(8)
    at += 8
    moment = b"PNET\x01\x03" + recorded[12:at]
    frames = []
    for _ in range(2):
        end = at + 4 + 4 * struct.unpack_from("<I", recorded, at)[0]
        assert recorded[end:end+8] == bytes(8)
        frames.append(recorded[at:end] + bytes(5))
        at = end + 8
    assert at == len(recorded)
    start = b"PSTR\x01\x01" + struct.pack("<Q", 30) + moment
    batch = b"PSTR\x01\x02" + struct.pack("<QI", 30, 2) + b"".join(frames)
    end = b"PSTR\x01\x03"
    status, summary, errors = receive_stream([*play, "--record-input", "viewer.penrec"],
                                            [start, batch, start, batch, end])
    assert status == 0 and "frames=4 " in summary, (summary, errors)
    assert re.search(r"fnv1a=\w+", live.stdout)[0] in summary
    assert (build / "viewer.penrec").read_bytes() == recorded
    status, _, errors = receive_stream([pen, "run", "--game", game], [start, batch, batch])
    assert status and "invalid at frame 32" in errors, errors
    print("[PASS] packaged spectator, fragmented start, stream rewind, exact recording and skipped frame refusal")

    # A late join gets a checkpoint at or before the current position,
    # then contiguous frame batches up to End. The player runs without
    # --record-input, exercising eviction of the old history.
    with subprocess.Popen([*play, "--broadcast", "127.0.0.1:0", "--frames", "360"],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as host:
        try:
            assert select.select([host.stderr], [], [], 15)[0]
            line = host.stderr.readline().strip()
            assert "streaming to viewers" in line, line
            with socket.create_connection(("127.0.0.1", int(line.rsplit(":", 1)[1])), 10) as client:
                upgrade(client)
                initial = message(client)
                assert initial[:6] == b"PSTR\x01\x01" and initial[14:20] == b"PNET\x01\x03"
                pos = struct.unpack_from("<Q", initial, 6)[0]
                while (data := message(client)) != end:
                    assert data[:6] == b"PSTR\x01\x02"
                    first, count = struct.unpack_from("<QI", data, 6)
                    assert first == pos and 0 < count <= 600
                    pos += count
                assert pos == 360
            assert host.wait(timeout=10) == 0
        finally:
            if host.poll() is None:
                host.terminate()
    print("[PASS] packaged broadcast, contiguous inputs across checkpoint rotation and clean end")
