"""Package updates over a real loopback socket. Never launch received files."""
import hashlib
import json
import os
from pathlib import Path
import re
import select
import shutil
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
        push(None, extra=("--run", "pen"))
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


def check_pushed_game(pen, scratch, game):
    """The receiver should play only the Wasm guest with its installed runtime."""
    root = Path(scratch) / "pushed"
    src, dest = root / "export", root / "receiver"
    shutil.copytree(game, src / "game")
    for entry in ("play", "pen", "Example Game"):
        (src / entry).write_bytes(b"not an executable")
        (src / entry).chmod(0o755)
    (src / "unrelated").write_bytes(b"data")
    env = dict(os.environ, PEN_SMOKE_FRAMES="2", PEN_STEAM="0")
    for key in ("DISPLAY", "WAYLAND_DISPLAY", "SDL_VIDEODRIVER"):
        env.pop(key, None)
    local = subprocess.check_output(
        [Path(pen).with_name("player-bin"), "--allow-files", src, "--", "--game", src / "game",
         "--headless", "--frames", "2"], timeout=20, text=True, env=env)
    expected = re.search(r"frames=2 schema=\d+ fnv1a=\w+", local)[0].encode()
    host = subprocess.Popen(
        [pen, "serve", "--listen", "127.0.0.1:0", "--dir", dest, "--token", "fixture", "--allow-run"],
        stderr=subprocess.PIPE, start_new_session=True, env=env, bufsize=0)

    def receive(pattern):
        lines = []
        while select.select([host.stderr], [], [], 15)[0]:
            line = host.stderr.readline()
            if not line:
                break
            lines.append(line)
            if match := re.search(pattern, line):
                return match[0]
        raise AssertionError((pattern, lines, host.poll()))

    try:
        address = receive(rb"127\.0\.0\.1:\d+").decode()

        def request(entry, *, ok=True, source=src):
            result = subprocess.run(
                [pen, "push", address, "--token", "fixture", "--package", source, "--name", "Example Game",
                 "--run", entry], capture_output=True, timeout=30, text=True)
            assert (result.returncode == 0) == ok, result
            if ok:
                assert f"started {entry}" in result.stderr, result
                receive(expected)
            return result.stderr

        live = dest / "Example Game"
        request("unrelated", ok=False)
        assert not live.exists()
        request("play")
        (live / "data").mkdir(exist_ok=True)
        (live / "data/save").write_bytes(b"local")
        wasm = src / "game/game.wasm"
        raw = wasm.read_bytes()
        wasm.write_bytes(b"broken")
        assert "game.wasm" in request("pen", ok=False)
        assert (live / "game/game.wasm").read_bytes() == raw
        wasm.write_bytes(raw)
        assert "0 of" in request("Example Game")
        assert (live / "data/save").read_bytes() == b"local"
        request("game.wasm", source=src / "game")
        assert (live / "data/save").read_bytes() == b"local"
    finally:
        if host.poll() is None:
            host.terminate()
        host.wait(timeout=10)
        host.stderr.close()
    print("[PASS] opt-in pushed game playback, local player hash, bad replacement and saves")
