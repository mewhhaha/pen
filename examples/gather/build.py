"""Build the Goose game and mod for Pen's small pointer-based guest ABI."""
from pathlib import Path
import os
import re
import shutil
import subprocess
import sys
import tempfile

here = Path(__file__).resolve().parent
repo = here.parents[1]


def build(output):
    output.mkdir(parents=True, exist_ok=True)
    compiler = os.getenv("GOOSEW_BIN")
    if not compiler:
        compiler = next((str(path) for path in [
            repo.parent / "goose-to-wasm/build/bin/goosew",
            repo / "pen-goose/toolchain/goosew/bin/goosew",
        ] if path.is_file()), "goosew")
    with tempfile.TemporaryDirectory() as work:
        wasm = Path(work) / "game.wasm"
        wat = wasm.with_suffix(".wat")
        for name in ["game", "sticky"]:
            subprocess.run([compiler, here / (name+".goose"), "--target", "wasm-direct",
                            "-O2", "-o", wasm], check=True)
            subprocess.run(["wasm-opt", "--all-features", "-O2", wasm, "-S", "-o", wat], check=True)
            # Wasm32 Goose slices use the low word for the address. Resolve
            # this one intrinsic and lower runtime abort to a WebAssembly trap.
            source = wat.read_text()
            implementations = []
            for module, symbol, body in [
                    ("env", "address", "(i32.wrap_i64 (local.get 0))"),
                    ("goose", "abort", "(unreachable)")]:
                pattern = rf' \(import "{module}" "{symbol}" (\(func .*)\)\)'
                match = re.search(pattern, source)
                if not match:
                    raise RuntimeError(f"missing {symbol} import")
                implementations.append(f"{match[1]} {body})")
                source = source.replace(match[0], "")
            source = source.replace('(import "env" "exchange"', '(import "pen:guest/1" "exchange"')
            source = source.replace('(export "allocate"', '(export "pen:allocate"')
            if name == "game":
                source = source.replace('(export "_start"', '(export "pen:main"')
            wat.write_text(source.rstrip()[:-1] + "\n".join(implementations) + "\n)\n")
            target = output / (name+".wasm")
            subprocess.run(["wasm-opt", "--all-features", "-O2", wat, "-o", target], check=True)
    shutil.copytree(here / "assets", output / "assets", dirs_exist_ok=True)
    (output / "game.json").write_text('{"name":"gather","title":"Gather"}\n')


if __name__ == "__main__":
    build(Path(sys.argv[1]))
