"""Compare the default Pen platform to Goose sessions using a real game."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

from test_pen_goose import PEN_GOOSE_DIR, ensure_rust_guest_bundle

OUT = Path(PEN_GOOSE_DIR) / "out"


def run(*args, success=True):
    env = dict(os.environ, PEN_WTIME_AOT="0")
    env.pop("PEN_GOOSE_SESSION", None)
    result = subprocess.run(args, env=env, text=True, capture_output=True, timeout=180)
    assert (result.returncode == 0) == success, (args, result.stderr, result.stdout)
    return result.stdout + result.stderr


def compare(left, right, files):
    for file in files:
        assert (left / file).read_bytes() == (right / file).read_bytes(), file


def verify(tmp, gpu, web):
    game, _ = ensure_rust_guest_bundle(tmp)
    script = "wait=3 key=ArrowRight wait=12 key=Space wait=6"
    rust, goose = tmp / "rust", tmp / "goose"
    platform = OUT / "pen-platform"
    for host, directory in [(OUT / "pen-host", rust), (platform, goose)]:
        log = run(host, "packets", directory, "--game", game, "--script", script)
        assert ("(Goose session)" in log) == (directory == goose), log
    files = [p.relative_to(rust) for p in rust.rglob("*") if p.is_file()]
    assert Path("native.snapshot") in files and any(p.parent.name == "output" for p in files)
    compare(rust, goose, files)
    print("Rust and Goose platform packets and final snapshot match")

    package = tmp / "native"
    run(platform, "build", "--game", game, "--no-optimize", "--out", package, "--store", tmp / "store")
    assert (package / "game/goose.wasm").read_bytes() == (Path(game) / "game.wasm").read_bytes()
    assert (package / "pen-goose-session").read_bytes() == (OUT / "session-bin").read_bytes()
    shipped_packets = tmp / "shipped-packets"
    log = run(package / "gather", "packets", shipped_packets, "--game", package / "game", "--script", script)
    assert "(Goose session)" in log, log
    compare(rust, shipped_packets, files)
    if gpu:
        shipped = tmp / "shipped"
        for host, directory in [(OUT / "pen-host", rust), (platform, goose), (package / "gather", shipped)]:
            source = [] if directory == shipped else ["--game", game]
            log = run(host, *source, "--headless", "--size", "320x240",
                      "--script", script + " shot=frame", "--shots", directory,
                      "--data", directory / "data", "--record-input", directory / "input.penrec")
            assert ("(Goose session)" in log) == (directory != rust), log
        for other in goose, shipped:
            compare(rust, other, ["frame.png", "input.penrec"])
        print("Headless GPU capture and input recording match, including the shipped player")

    # A missing interpreter must not silently switch the game to Wasmtime.
    (package / "pen-goose-session").unlink()
    error = run(package / "gather", "packets", tmp / "failure", "--game", package / "game",
                "--frames", "1", success=False)
    assert "starting the Goose session worker" in error, error
    print("Native package requires its Goose session worker")
    if web:
        site = tmp / "web"
        run(platform, "build", "--web", "--game", game, "--no-optimize", "--out", site)
        assert (site / "guest.js").read_bytes() == (OUT / "guest.mjs").read_bytes()
        assert (site / "session.wasm").read_bytes() == (OUT / "session.wasm").read_bytes()
        assert (site / "session.wasm.br").is_file()
        print("Browser export includes the Goose adapter and precompressed module")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--gpu", action="store_true", help="also compare native headless captures")
    parser.add_argument("--web", action="store_true", help="also build a site using PEN_WEB_HOST")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir="/var/tmp", prefix="pen-platform-") as directory:
        verify(Path(directory), args.gpu, args.web)
