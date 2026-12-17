"""Cross-link a precompiled guest in the CLI's private worker directory."""
import argparse
from pathlib import Path
import subprocess
import tempfile

from portable import TARGETS, compile_objects, toolchain


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("platform", choices=TARGETS)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("cpu", nargs="?", default="")
    args = parser.parse_args()
    cc, jobs = toolchain(args.platform)
    if args.cpu:
        cpu = "x86_64_v2" if args.cpu == "generic" else args.cpu.replace("-", "_")
        cc.append("-mcpu=" + cpu)
    win = args.platform == "windows"
    library = "guest.dll" if win else "libguest.dylib"
    with tempfile.TemporaryDirectory(dir=Path.cwd()) as temp:
        root = Path(temp)
        code = root / "code"
        subprocess.run([args.compiler.resolve(), "game.wasm", "--backend", "c", "--cdylib", "-o", code], check=True)
        objects = compile_objects(code, root / "objects", cc, jobs, False)
        flags = ["-s", "-Wl,/Brepro"] if win else ["-Wl,-install_name,@rpath/" + library]
        subprocess.run([*cc, "-shared", *flags, *objects, "-o", root / library], check=True)
        (root / library).replace(library)


if __name__ == "__main__":
    main()
