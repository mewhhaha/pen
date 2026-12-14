"""Package updates over a real loopback socket. Never launch received files."""
import hashlib
import json
import os
from pathlib import Path
import re
import select
import signal
import socket
import struct
import subprocess


def message(stream):
    size, = struct.unpack("<I", stream.read(4))
    return json.loads(stream.read(size))


def interrupt(address, complete):
    host, port = address.split(":")
    data = b"next version"
    offer = dict(pen="push", version=1, name="Example", token="fixture", run=None,
                 files=[dict(path="game/game.wasm", size=len(data),
                             hash=hashlib.sha256(data).hexdigest(), executable=False)])
    raw = json.dumps(offer).encode()
    with socket.create_connection((host, int(port)), timeout=10) as client, client.makefile("rb") as stream:
        client.sendall(struct.pack("<I", len(raw)) + raw)
        assert message(stream)["need"] == [0]
        client.sendall(b"x" * (len(data) if complete else 3))
        if complete:
            assert message(stream)["failed"]


def check_push(pen, scratch, *, server=None, sender=None):
    root = Path(scratch) / "transfer"
    src, dest = root / "new", root / "live"
    live = dest / "Example"
    (src / "game").mkdir(parents=True)
    (src / "pen").write_bytes(bytes(range(256)) * 4096)
    (src / "pen").chmod(0o755)
    (src / "game/game.wasm").write_bytes(b"0123456789abcdef" * 65539 + b"padding!")
    (src / "game/game.json").write_text('{"name":"Example","title":"Example"}')
    (src / "game/empty file").touch()
    proc = subprocess.Popen([server or pen, "serve", "--listen", "127.0.0.1:0", "--dir", dest,
                             "--token", "fixture"], stderr=subprocess.PIPE, start_new_session=True,
                            text=True)
    try:
        assert select.select([proc.stderr], [], [], 20)[0], "no listener"
        line = proc.stderr.readline()
        match = re.search(r"127\.0\.0\.1:\d+", line)
        assert match, line
        address = match.group()

        def push(expected, token="fixture", extra=()):
            result = subprocess.run([sender or pen, "push", address, "--package", src, "--token", token, *extra],
                                    capture_output=True, timeout=60, text=True)
            assert (result.returncode == 0) == (expected is not None), result
            if expected is not None:
                assert f"{expected} of 4 files" in result.stderr, result

        push(None, "other")
        assert not live.exists()
        push(4)
        assert os.access(live / "pen", os.X_OK)
        for file in src.rglob("*"):
            if file.is_file():
                assert (live / file.relative_to(src)).read_bytes() == file.read_bytes()
        push(0)
        interrupt(address, False)
        interrupt(address, True)
        assert (live / "game/game.wasm").read_bytes() == (src / "game/game.wasm").read_bytes()
        (src / "game/game.wasm").write_bytes(b"replacement")
        if server is None:
            (live / "data").mkdir()
            (live / "data/save").write_bytes(b"local")
            (src / "pen").chmod(0o644)
        push(1)
        assert (live / "game/game.wasm").read_bytes() == b"replacement"
        if server is None:
            assert not os.access(live / "pen", os.X_OK)
            assert (live / "data/save").read_bytes() == b"local"
        assert list(dest.iterdir()) == [live]
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGTERM)
        proc.wait(timeout=10)
        proc.stderr.close()
    print("[PASS] push and serve, incremental and interrupted package transfers")
