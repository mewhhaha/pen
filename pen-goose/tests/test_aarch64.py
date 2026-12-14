"""Cross-package on Linux x86-64 and exercise both real launchers under QEMU."""

import os
import shutil
import subprocess
import tarfile
import tempfile
from pathlib import Path

from test_pen_goose import PEN_GOOSE, ensure_rust_guest_bundle

OUT = Path(PEN_GOOSE).parent
ARM = OUT / "aarch64"


def emulate(path):
    # Wrap only the ELF files in a private copy. Keep the actual launchers,
    # including their working directory changes and per-process file grants.
    path.rename(path.with_suffix(".elf"))
    path.write_text('#!/bin/bash\nexec "$QEMU_AARCH64" "$0.elf" "$@"\n')
    path.chmod(0o755)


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
    original = archive.read_bytes()
    with tarfile.open(archive) as package:
        package.extractall(dest, filter="data")
    for name in ("pen", "pen-fs"):
        assert (dest / name).read_bytes() == (ARM / ("player-bin" if name == "pen" else name)).read_bytes()
        emulate(dest / name)

    # A missing helper and a same-build player with the wrong role are both invalid.
    runtime = dev / "player-bin"
    shutil.copy2(ARM / "player-bin", runtime)
    for wrong_role in (False, True):
        if wrong_role:
            shutil.copy2(runtime, dev / "pen-fs")
        result = subprocess.run([*build, "--runtime", runtime], check=False, capture_output=True)
        assert result.returncode and b"directory device" in result.stderr, result
        assert archive.read_bytes() == original

    for source in [ARM / "pen", *ARM.glob("*.sh"), ARM / "pen-bin", ARM / "pen-fs"]:
        shutil.copy2(source, dev)
    emulate(dev / "pen-bin")
    emulate(dev / "pen-fs")
    project = tmp / "démo"
    subprocess.run([dev / "pen", "new", project], check=True)
    subprocess.run([dev / "pen", "check", "--project", project], check=True)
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
    assert not list(tmp.glob("pen-fs.*")), "directory helper left a temporary directory"


if __name__ == "__main__":
    os.environ.setdefault("QEMU_AARCH64", shutil.which("qemu-aarch64-static") or "qemu-aarch64")
    with tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR", "/var/tmp")) as root:
        os.environ["TMPDIR"] = str(Path(root).resolve())
        check(Path(root).resolve())
    print("[PASS] AArch64 cross-package, CLI, player and replay under QEMU")
