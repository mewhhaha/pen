"""Black-box TCP and browser wire tests. All listeners use loopback and port zero."""
from contextlib import contextmanager
import os
import select
import signal
import socket
import struct
import subprocess


@contextmanager
def listening(pen, host="127.0.0.1"):
    with subprocess.Popen([pen, "relay", "--listen", f"{host}:0"], stderr=subprocess.PIPE,
                          start_new_session=True) as server:
        try:
            assert select.select([server.stderr], [], [], 15)[0], "no relay announcement"
            line = server.stderr.readline().decode().strip()
            assert "listening for TCP and WebSocket" in line, line
            yield host.strip("[]"), int(line.rsplit(":", 1)[1])
        finally:
            if server.poll() is None:
                os.killpg(server.pid, signal.SIGTERM)
            server.wait(timeout=10)
            errors = server.stderr.read().decode()
            assert "runtime error" not in errors, errors


def read(sock, count):
    data = bytearray()
    while len(data) < count:
        block = sock.recv(count - len(data))
        assert block, f"peer closed after {len(data)} of {count} bytes"
        data.extend(block)
    return bytes(data)


def join(room, player, token=17):
    return struct.pack("<BBBQB", 1, player, 2, token, len(room)) + room


def frame(body):
    return struct.pack("<H", len(body)) + body


def receive(sock):
    return read(sock, int.from_bytes(read(sock, 2), "little"))


def masked(body, flags=130):
    header = bytes([flags, 128 + min(126, len(body))])
    if len(body) >= 126:
        header += struct.pack(">H", len(body))
    key = b"mask"
    return header + key + bytes(b ^ key[i % 4] for i, b in enumerate(body))


def message(sock, opcode=2):
    tag, count = read(sock, 2)
    assert tag == 128 + opcode and count <= 126, (tag, count)
    return read(sock, int.from_bytes(read(sock, 2), "big") if count == 126 else count)


def upgrade(sock):
    sock.sendall(b"GET /rooms HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
                 b"Connection: keep-alive, Upgrade\r\nSec-WebSocket-Version: 13\r\n"
                 b"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n")
    response = bytearray()
    while not response.endswith(b"\r\n\r\n"):
        response.extend(read(sock, 1))
        assert len(response) < 1024
    assert response.startswith(b"HTTP/1.1 101 ") and b"s3pPLMBiTxaQ9kYGzzhZRbK+xOo=" in response, response


def check_relay(pen):
    room = "雪".encode()
    with listening(pen) as addr, socket.create_connection(addr, 5) as native, \
            socket.create_connection(addr, 5) as web, socket.create_connection(addr, 5) as lobby:
        native.sendall(b"PENR" + frame(join(room, 0)))
        assert receive(native) == b"\x02\x00\x02"
        upgrade(web)
        packet = join(room, 1)
        web.sendall(masked(packet[:4], 2) + masked(b"hi", 137))
        assert message(web, 10) == b"hi"
        web.sendall(masked(packet[4:], 128))
        assert message(web) == b"\x02\x01\x02"
        lobby.sendall(b"PENR" + frame(join(b"a", 0)) + frame(join(room, 1)) + frame(b"\x07"))
        assert receive(lobby) == b"\x02\x00\x02"
        assert receive(lobby) == b"\x08\x02\x00\x01\x02\x01a\x02\x02\x03" + room
        # A refused move must leave the player in the first room.
        native.sendall(frame(join(b"a", 1, 21)) + frame(b"\x03\x1f\x01hello"))
        assert message(web) == b"\x03\x00\x01hello"
        payload = bytes(range(256)) * 255 + bytes(217)
        wire = masked(b"\x03\x1f\x00" + payload)
        web.sendall(wire[:5])
        # Do not let an incomplete message stall other peers. Exceed one
        # poll budget and verify that the remaining frames are delivered.
        lobby.sendall(b"".join(frame(struct.pack("<BI", 4, n)) for n in range(150)))
        for n in range(150):
            assert receive(lobby) == struct.pack("<BI", 5, n)
        web.sendall(wire[5:])
        assert receive(native) == b"\x03\x01\x00" + payload
        native.sendall(frame(b"\x03\x00\x01" + payload))
        assert message(web) == b"\x03\x00\x01" + payload
        lobby.sendall(frame(b"\x06\x00") + frame(b"\x07"))
        assert receive(lobby) == b"\x08\x01\x00\x02\x02\x03" + room
        web.sendall(masked(b"\x03\xe8", 136))
        assert message(web, 8) == b"\x03\xe8"
        assert web.recv(1) == b""
        with socket.create_connection(addr, 5) as other:
            upgrade(other)
            other.sendall(masked(b"hello", 129))
            assert message(other, 8) == b"\x03\xeb"
    print("[PASS] mixed TCP and WebSocket relay rooms, fragmentation, forwarding and lobby")
