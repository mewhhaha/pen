"""Cross-package on Linux x86-64 and exercise both real launchers under QEMU."""

import os
import select
import shutil
import socket
import struct
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

from test_pen_goose import PEN_GOOSE, check_guest_memory, ensure_rust_guest_bundle
from player_packets import CAPTURE, compare_capture, packet_reference

OUT = Path(PEN_GOOSE).parent
ARM = OUT / "aarch64"


def emulate(path):
    # Wrap only the ELF files in a private copy. Keep the actual launchers,
    # including their working directory changes and per-process file grants.
    os.environ.setdefault("QEMU_AARCH64", shutil.which("qemu-aarch64-static") or "qemu-aarch64")
    path.rename(path.with_suffix(".elf"))
    # QEMU redirects / into its sysroot. The static wtime-aot runtime
    # opens / as the root of its file grant and needs the actual host tree.
    prefix = "unset QEMU_LD_PREFIX\n" if path.name in ("pen", "pen-bin") else ""
    path.write_text(f'#!/bin/bash\n{prefix}exec "$QEMU_AARCH64" "$0.elf" "$@"\n')
    path.chmod(0o755)


def desktop(tmp, bundle, runtime):
    dest = tmp / "desktop"
    archive = tmp / "desktop.tar"
    build = [
        PEN_GOOSE,
        "build",
        "--no-optimize",
        "--game",
        bundle,
        "--target",
        "aarch64-unknown-linux-gnu",
        "--desktop",
        "--network",
        "--out",
        archive,
    ]
    devices = ["pen", "pen-window", "pen-access", "pen-socket"]
    gpu = "--gpu" in sys.argv
    if gpu:
        build.append("--gpu")
        devices.append("pen-window-gpu")
    aot = "--aot" in sys.argv
    if aot:
        build.append("--aot")
        devices.append("pen-guest")
    subprocess.run(build, check=True)
    original = archive.read_bytes()
    with tarfile.open(archive) as package:
        package.extractall(dest, filter="data")
    if gpu:
        for lib in ("libpen-gpu-callbacks.so", "libwgpu_native.so"):
            assert (dest / lib).read_bytes() == (ARM / lib).read_bytes()
    if aot:
        callback = "libpen-aot-callback.so"
        assert (dest / callback).read_bytes() == (ARM / callback).read_bytes()
        assert struct.unpack_from("<HH", (dest / "guest.so").read_bytes(), 16) == (3, 183)
    for name in devices:
        assert (dest / name).read_bytes() == (ARM / ("player-bin" if name == "pen" else name)).read_bytes()
        emulate(dest / name)

    # A same-build device for a different role must not replace the archive.
    shutil.copy2(ARM / "pen-access", runtime.parent / "pen-access")
    shutil.copy2(ARM / "pen-access", runtime.parent / "pen-window")
    result = subprocess.run([*build, "--runtime", runtime], check=False, capture_output=True)
    assert result.returncode and b"incompatible AArch64 pen-window" in result.stderr, result
    assert archive.read_bytes() == original
    if gpu:
        for name in ("pen-window", "pen-window-gpu", "libwgpu_native.so"):
            shutil.copy2(ARM / name, runtime.parent / name)
        # A different library with a valid AArch64 ELF header must fail too.
        with (runtime.parent / "libwgpu_native.so").open("ab") as lib:
            lib.write(b"changed")
        result = subprocess.run([*build, "--runtime", runtime], capture_output=True)
        assert result.returncode and b"incompatible AArch64 libwgpu_native.so" in result.stderr, result
        assert archive.read_bytes() == original

    env = dict(
        os.environ,
        SDL_VIDEODRIVER="dummy",
        SDL_RENDER_DRIVER="software",
        SDL_AUDIODRIVER="dummy",
        WTIME_AOT_BIN="/no/compiler/on/target",
        PEN_STEAM="0",
        PEN_KERNELS="0",
        PEN_A11Y_ATSPI="0",
    )
    play = [dest / "play", "--size", "160x128"]
    subprocess.run(
        [*play, "--frames", "4", "--fps", "60", "--record-input", "live.rec", "--shot", "live.png"],
        cwd=dest,
        env=env,
        check=True,
        timeout=40,
    )
    subprocess.run(
        [*play, "--headless", "--replay", "live.rec", "--shot", "replay.png"],
        cwd=dest,
        env=env,
        check=True,
        timeout=40,
    )
    assert (dest / "replay.png").read_bytes() == (dest / "live.png").read_bytes()

    assert (dest / "live.png").read_bytes() == (tmp / "final.png").read_bytes()
    if gpu:
        # Device input differs from a fresh headless run. Replay the same
        # recording on the native reference and both ARM64 GPU paths.
        subprocess.run(
            [
                PEN_GOOSE,
                "run",
                bundle,
                "--headless",
                "--size",
                "160x128",
                "--replay",
                dest / "live.rec",
                "--trace",
                tmp / "desktop.trace",
                "--data",
                tmp / "native-data",
            ],
            cwd=tmp,
            env=env,
            check=True,
            timeout=30,
        )
        reference = (tmp / "desktop.trace").read_text()
        for headless, name in (([], "window"), (["--headless"], "offscreen")):
            subprocess.run(
                [*play, *headless, "--gpu", "--frames", "4", "--replay", "live.rec", "--shot", name + ".png", "--trace", name],
                cwd=dest,
                env=env,
                check=True,
                timeout=180,
            )
            actual = (dest / name).read_text()
            assert actual == reference, (name, actual, reference)
        assert (dest / "window.png").read_bytes() == (dest / "offscreen.png").read_bytes()
        print("[PASS] ARM64 Vulkan window and offscreen replay")
    packet_reference(PEN_GOOSE, bundle, tmp / "host-packets")
    subprocess.run([dest / "play", "packets", *CAPTURE, tmp / "arm capture"],
                   env=env, cwd=tmp, check=True, timeout=45)
    compare_capture(tmp / "host-packets", tmp / "arm capture")
    print("[PASS] ARM64 packaged capture from outside the game directory")
    if aot:
        # A launcher started elsewhere must still use its packaged guest.
        (dest / "guest.so").unlink()
        failure = subprocess.run(
            [*play, "--headless", "--frames", "1"],
            env=env,
            cwd=tmp,
            timeout=10,
            check=False,
            capture_output=True,
        )
        assert failure.returncode, failure
        print("[PASS] ARM64 precompiled guest with no target compiler")

    tone = (Path(__file__).resolve().parents[2] / "crates/pen/src/audio/testdata/tone.opus").read_bytes()
    message = struct.pack("<II", 3, len(tone)) + tone + bytes(4)
    samples = []
    for folder in (OUT, dest):
        data = subprocess.run(
            [folder / "pen-window", "--audio"],
            input=message,
            env=env,
            stdout=subprocess.PIPE,
            timeout=10,
            check=True,
        ).stdout
        (frames,) = struct.unpack_from("<I", data)
        assert frames == 12000 and len(data) == 8 + frames * 8
        samples.append(struct.unpack_from(f"<{2 * frames}f", data, 4))
    assert max(map(abs, samples[0])) > 0.01
    assert max(abs(x - y) for x, y in zip(*samples)) < 0.0001

    with subprocess.Popen(
        [dest / "pen-socket"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env
    ) as device:

        def read(n):
            assert select.select([device.stdout], [], [], 10)[0], "socket device timed out"
            return device.stdout.read(n)

        try:
            device.stdin.write(bytes(4))
            device.stdin.flush()
            (port,) = struct.unpack("<I", read(4))
            with socket.create_connection(("127.0.0.1", port), timeout=10) as client:
                client.sendall(b"hello")
                assert read(9) == struct.pack("<I", 5) + b"hello"
                device.stdin.write(struct.pack("<I", 2) + b"ok" + bytes(4))
                device.stdin.close()
                assert client.recv(2, socket.MSG_WAITALL) == b"ok"
            assert device.wait(timeout=10) == 0
        finally:
            if device.poll() is None:
                device.kill()
    print("[PASS] AArch64 GNU desktop package, SDL replay, Opus and loopback under QEMU")


def check(tmp):
    bundle, _ = ensure_rust_guest_bundle(tmp)
    archive = tmp / "arm.tar"
    dest = tmp / "shipping"
    dev = tmp / "development"
    dev.mkdir()
    build = [
        PEN_GOOSE,
        "build",
        "--no-optimize",
        "--game",
        bundle,
        "--target",
        "aarch64-unknown-linux-musl",
        "--out",
        archive,
    ]
    subprocess.run(build, check=True)
    with tarfile.open(archive) as package:
        package.extractall(dest, filter="data")
    assert (dest / "pen").read_bytes() == (ARM / "player-bin").read_bytes()
    assert not (dest / "pen-fs").exists() and not (dest / "filesystem.sh").exists()
    emulate(dest / "pen")
    runtime = dev / "player-bin"
    shutil.copy2(ARM / "player-bin", runtime)
    for source in [ARM / "pen", *ARM.glob("*.sh"), ARM / "pen-bin"]:
        shutil.copy2(source, dev)
    emulate(dev / "pen-bin")
    project = tmp / "démo"
    subprocess.run([dev / "pen", "new", project], check=True)
    subprocess.run([dev / "pen", "check", "--project", project], check=True)
    check_guest_memory(tmp, dev / "pen-bin", dest / "pen")
    flags = ["--headless", "--frames", "4", "--size", "160x128"]
    for folder, cmd in (
        (tmp, [PEN_GOOSE, "run", bundle, "--data", tmp / "native-data"]),
        (dev, [dev / "pen", "run", bundle, "--data", tmp / "arm-data"]),
        (dest, [dest / "play"]),
    ):
        subprocess.run(
            [*cmd, *flags, "--trace", "trace", "--shot", "final.png", "--record-input", "live.rec"],
            cwd=folder,
            check=True,
        )
        for name in ("trace", "final.png", "live.rec"):
            assert (folder / name).read_bytes() == (tmp / name).read_bytes(), (folder, name)
    subprocess.run(
        [dest / "play", "--headless", "--size", "160x128", "--replay", "live.rec", "--shot", "replay.png"],
        cwd=tmp,
        check=True,
    )
    assert (dest / "replay.png").read_bytes() == (tmp / "final.png").read_bytes()
    if {"--desktop", "--aot", "--gpu"}.intersection(sys.argv):
        desktop(tmp, bundle, runtime)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR", "/var/tmp")) as root:
        os.environ["TMPDIR"] = str(Path(root).resolve())
        check(Path(root).resolve())
    print("[PASS] AArch64 cross-package, CLI, player and replay under QEMU")
