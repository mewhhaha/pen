"""Measure headless pictures from two players running one prebuilt bundle."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

from PIL import Image, ImageChops, ImageStat

from compare_games import GDEV_SCRIPT
from test_pen_goose import PEN_GOOSE, find_reference_pen, sha256_file


def measure(args, root):
    bundle = args.bundle.resolve()
    script = (GDEV_SCRIPT if args.gdev else args.script) + " shot=frame"
    print(f"guest {sha256_file(bundle / 'game.wasm')}", flush=True)
    records, pictures = [], []
    for name, runner, binary, command in (
        ("rust", args.reference_pen, args.reference_pen, ["--game", bundle, "--headless"]),
        ("goose", args.goose, args.goose.with_name("pen-bin"), ["run", bundle, "--gpu"] + (["--aot"] if args.aot else [])),
    ):
        folder = root / name
        data = folder / "data"
        data.mkdir(parents=True)
        record = folder / "record.penrec"
        print(f"{name} {sha256_file(binary)}", flush=True)
        with (folder / "run.log").open("w") as log:
            result = subprocess.run(
                [runner, *command, "--size", args.size, "--script", script,
                 "--shots", folder, "--data", data, "--record-input", record],
                env={**os.environ, "PEN_WTIME_AOT": "0"}, stdout=log, stderr=subprocess.STDOUT,
            )
        if result.returncode:
            raise RuntimeError((folder / "run.log").read_text()[-1500:])
        records.append(sha256_file(record))
        with Image.open(folder / "frame.png") as picture:
            pictures.append(picture.convert("RGB"))
    if records[0] != records[1]:
        raise AssertionError(f"input recordings differ {records}")
    if pictures[0].size != pictures[1].size:
        raise AssertionError(f"picture sizes differ {[p.size for p in pictures]}")
    error = ImageChops.difference(*pictures)
    error.save(root / "difference.png")
    mean = sum(ImageStat.Stat(error).mean) / 3
    r, g, b = error.split()
    worst = ImageChops.lighter(ImageChops.lighter(r, g), b)
    above = sum(worst.histogram()[6:])
    print(f"input {records[0]}  mean RGB error {mean:.5f}/255  max {worst.getextrema()[1]}  pixels over 5 {above}")
    if args.max_mean is not None and mean > args.max_mean:
        raise AssertionError(f"{mean:.5f} exceeds {args.max_mean}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path, help="directory with game.wasm and assets")
    parser.add_argument("--reference-pen", type=Path, default=find_reference_pen())
    parser.add_argument("--goose", type=Path, default=Path(PEN_GOOSE))
    parser.add_argument("--aot", action="store_true", help="use the native wtime-aot guest worker on the Goose side")
    parser.add_argument("--size", default="640x480")
    parser.add_argument("--out", type=Path, help="new directory for pictures, recordings and logs")
    parser.add_argument("--max-mean", type=float, help="fail above this mean absolute RGB error")
    scripts = parser.add_mutually_exclusive_group()
    scripts.add_argument("--script", default="wait=4", help="input script before the final screenshot")
    scripts.add_argument("--gdev", action="store_true", help="use the Gdev gameplay script")
    args = parser.parse_args()
    if not args.reference_pen:
        parser.error("--reference-pen is required when the reference player is not installed")
    if args.out:
        args.out.mkdir(parents=True)
        measure(args, args.out.resolve())
    else:
        with tempfile.TemporaryDirectory(dir="/var/tmp") as tmp:
            measure(args, Path(tmp))
