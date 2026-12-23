"""Cross-link a precompiled guest in the CLI's private worker directory."""
import argparse
from pathlib import Path
import subprocess
import tempfile

from portable import TARGETS, assemble, toolchain


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("platform", choices=TARGETS)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("cpu", nargs="?", default="")
    args = parser.parse_args()
    cc = toolchain(args.platform)[0]
    win = args.platform == "windows"
    library = "guest.dll" if win else "libguest.dylib"
    arch = TARGETS[args.platform].split("-")[0]
    with tempfile.TemporaryDirectory(dir=Path.cwd()) as temp:
        root = Path(temp)
        code = root / "code"
        # The compiler has already explained a guest that it cannot compile.
        if subprocess.run([args.compiler.resolve(), "--allow-files", "/", "--", "--library", arch,
                           Path("game.wasm").resolve(), code, args.cpu]).returncode:
            return 1
        objects = assemble(code, cc, ["library.c", "process.S"])
        flags = ["-s", "-Wl,/Brepro"] if win else ["-Wl,-install_name,@rpath/" + library]
        subprocess.run([*cc, "-shared", *flags, *objects, "-o", root / library], check=True)
        (root / library).replace(library)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
