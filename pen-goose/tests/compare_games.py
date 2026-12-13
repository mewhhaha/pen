#!/usr/bin/env python3
"""Compare packet files and the final snapshot from two hosts on built Squid games."""
import argparse
import hashlib
from pathlib import Path
import json
import shutil
import subprocess
import tempfile

from test_pen_goose import PEN_GOOSE, find_rust_pen

GDEV_SCRIPT = (
    "wait=30 console=7,0 wait=30 key=F2 wait=5 key=PageDown wait=2 "
    "key=PageDown wait=2 key=PageDown wait=30"
)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def compare(rust, name, checkout, frames, script):
    with tempfile.TemporaryDirectory(dir="/var/tmp") as tmp:
        root = Path(tmp)
        # Both hosts read the same compiled guest, even during a sibling rebuild.
        bundle = root / name
        bundle.mkdir()
        wasm = bundle / "game.wasm"
        shutil.copyfile(checkout / ".pen/runtime/game.wasm", wasm)
        (bundle / "game.json").write_text(json.dumps({"name": name, "title": name}))
        shutil.copytree(checkout / "src/assets", bundle / "assets", copy_function=shutil.copyfile)
        scene = checkout / "src/main.scene"
        if scene.is_file():
            shutil.copyfile(scene, bundle / "main.scene")
        print(f"{name} guest {sha(wasm)}", flush=True)
        for host, output in [(rust, "rust"), (PEN_GOOSE, "goose")]:
            cmd = [host, "packets", root / output, "--game", bundle, "--frames", str(frames)]
            if script:
                cmd.extend(["--script", script])
            subprocess.run(cmd, check=True)
        files = [f"{kind}/{i:05d}.f32" for i in range(frames) for kind in ("input", "output")]
        for path in files + ["native.snapshot"]:
            a = (root / "rust" / path).read_bytes()
            b = (root / "goose" / path).read_bytes()
            if a != b:
                offset = next((i for i, (x, y) in enumerate(zip(a, b)) if x != y), min(len(a), len(b)))
                raise AssertionError(f"{name} {path} differs at byte {offset} (sizes {len(a)}, {len(b)})")
        print(f"[PASS] {name} matched {frames} input/output pairs and the final snapshot")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rust-pen", type=Path, default=find_rust_pen())
    parser.add_argument("--gdev", type=Path)
    parser.add_argument("--wchair", type=Path)
    args = parser.parse_args()
    if not args.rust_pen or not (args.gdev or args.wchair):
        parser.error("provide a Rust pen executable and at least one built game checkout")
    print(f"Rust {sha(args.rust_pen)}, Goose {sha(Path(PEN_GOOSE + '-bin'))}")
    if args.wchair:
        compare(args.rust_pen, "wchair", args.wchair, 10, "")
    if args.gdev:
        compare(args.rust_pen, "gdev", args.gdev, 120, GDEV_SCRIPT)


if __name__ == "__main__":
    main()
