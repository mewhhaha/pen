"""Build on Linux, then exercise the actual game package on Windows, Wine or macOS."""
import argparse
import array
import hashlib
import json
import math
import os
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import wave

from services import make_guest, recorded_events

TARGETS = {"windows": "x86_64-pc-windows-gnu", "macos-arm64": "aarch64-apple-darwin",
           "macos-x64": "x86_64-apple-darwin"}
NAME = "Gather Lab"
TITLE = "A & <B> 雪"


def executable(root, platform):
    if platform == "windows":
        return root / "export" / f"{NAME}.exe"
    return root / "export" / f"{NAME}.app" / "Contents" / "MacOS" / NAME


def audio_game(root, opus):
    game = root / ("opus" if opus else "voice")
    assets = game / "assets"
    assets.mkdir(parents=True)
    name = "tone.ogg" if opus else "step.wav"
    (assets / "catalog.json").write_text(json.dumps(dict(meshes=[], materials=[], sounds=[name])))
    if opus:
        tone = Path(__file__).resolve().parents[2] / "crates/pen/src/audio/testdata/tone.opus"
        shutil.copyfile(tone, assets / name)
    else:
        with wave.open(str(assets / name), "wb") as stream:
            stream.setparams((1, 2, 48000, 0, "NONE", "PCM"))
            stream.writeframes(struct.pack("<1600h", *([16384] * 800 + [-16384] * 800)))
    bus = (0.5, 24000, 0, 0, 1, 0, 0, 0, 0, 0)
    voice = (17, 0, 0, 1, -1, 1, 24000, 0, 1, 0, 0, 0)
    make_guest(game, [(42, 3, 0, [0]*4, [])], buses=[bus], voices=[voice])


def prepare(root, platform, gpu):
    from test_pen_goose import ensure_rust_guest_bundle, PEN_GOOSE
    root.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=root) as scratch:
        game = Path(ensure_rust_guest_bundle(scratch)[0])
        (game / "game.json").write_text(json.dumps({"name": NAME, "title": TITLE}))
        pen = Path(PEN_GOOSE).resolve()
        target = TARGETS[platform]
        windows = platform == "windows"
        device = pen.parent / platform / ("pen-window.exe" if windows else "pen-window")
        player = pen.parent / platform / ("player.exe" if windows else "player")
        build = [pen, "build", "--no-optimize", "--game", game, "--desktop", "--out", root / "export"]
        options = ["--target", target] if platform != "macos-x64" else ["--runtime", player]
        if gpu:
            options.append("--gpu")
        if platform == "macos-arm64":
            options.append("--bundle-id=com.pen.gather")
        subprocess.run([*build, *options], check=True)

        # Invalid builds must preserve the previous complete distribution.
        for args, why in [(["--runtime", device], "incompatible Goose player"),
                          (["--runtime", player, "--target", "x86_64-unknown-linux-gnu"], "does not match"),
                          ([*options, "--bundle-id", "bad/id"], "--bundle-id")]:
            result = subprocess.run([*build, *args], capture_output=True, text=True)
            assert result.returncode and why in result.stderr, result.stderr
        exe = executable(root, platform)
        manifest = json.loads((root / "export/game/files.json").read_bytes())
        assert manifest["game"] == NAME
        records = {row["path"]: row for row in manifest["files"]}
        assert records[exe.relative_to(root / "export").as_posix()]["executable"]
        for rel, row in records.items():
            path = root / "export" / rel
            with path.open("rb") as stream:
                assert hashlib.file_digest(stream, "sha256").hexdigest() == row["digest"], rel
            assert row["size"] == path.stat().st_size
        # The next tar header starts on a 512-byte boundary even
        # when the streamed executable ends in a partial block.
        archive = Path(scratch) / "player.tar"
        subprocess.run([*build[:-1], archive, *options], check=True)
        with tarfile.open(archive) as tar:
            assert sorted(tar.getnames()) == sorted(records)
            for entry in tar:
                row = records[entry.name]
                with tar.extractfile(entry) as stream:
                    assert hashlib.file_digest(stream, "sha256").hexdigest() == row["digest"]
        assert exe.read_bytes() == player.read_bytes()
        dest = exe.parent if windows else exe.parent.parent / "Resources"
        assert (dest / "game/game.wasm").read_bytes() == (game / "game.wasm").read_bytes()
        for filename in ("LICENSE.SDL2", "LICENSE.OPUS"):
            assert (dest / filename).stat().st_size > 100
        if gpu:
            assert (dest / "LICENSE.WGPU").is_file()
            assert (exe.parent / ("wgpu_native.dll" if windows else "libwgpu_native.dylib")).is_file()
        if not windows:
            with (exe.parent.parent / "Info.plist").open("rb") as stream:
                app = plistlib.load(stream)
            assert app["CFBundleExecutable"] == NAME and app["CFBundleDisplayName"] == TITLE
            expected = "com.pen.gather" if platform == "macos-arm64" else "pen.Gather-Lab"
            assert app["CFBundleIdentifier"] == expected
            assert app["LSMinimumSystemVersion"] == "11.0" and app["NSHighResolutionCapable"]
        # Baseline PE and Mach-O files can exceed a Goose allocation region.
        # Apply an update with an unchanged player, keeping the installed saves.
        from patches import manifest as verify_folder
        installed = Path(scratch) / "installed"
        (game / "game.json").write_text(json.dumps({"name": NAME, "title": "Earlier title"}))
        subprocess.run([*build[:-1], installed, *options], check=True)
        save = installed / "data" / "slot"
        save.parent.mkdir(exist_ok=True)
        save.write_bytes(b"saved game")
        patch = Path(scratch) / "update.patch"
        subprocess.run([pen, "patch", installed, root / "export", "--out", patch], check=True)
        subprocess.run([pen, "apply", patch, installed], check=True)
        assert patch.stat().st_size < 65536 and save.read_bytes() == b"saved game"
        assert verify_folder(installed) == manifest and not list(Path(scratch).glob(".pen-build-*"))

        subprocess.run([pen, "run", "--headless", "--game", game, "--frames", "4", "--size", "160x128",
                        "--record-input", root / "linux.rec", "--screenshot", root / "linux.png"], check=True)
    audio_game(root, False)
    audio_game(root, True)
    print(f"[PASS] {platform} layout, metadata, source/target checks, manifest, staging and patch with saves")


def run(root, platform, gpu):
    windows = platform == "windows"
    wine = windows and sys.platform != "win32"
    exe = executable(root, platform)
    cwd = root / "outside the app"
    cwd.mkdir(exist_ok=True)

    def play(*args, audio=None):
        device = dict(SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", PEN_KERNELS="0", PEN_STEAM="0",
                      SDL_AUDIODRIVER="disk" if audio else "dummy", SDL_DISKAUDIOFILE="output.raw")
        env = dict(os.environ, **device)
        for key in ("DISPLAY", "WAYLAND_DISPLAY", "SDL_DISKAUDIODELAY", "SteamAppId", "SteamGameId"):
            env.pop(key, None)
        if "--gpu" not in args:
            args = ("--software", *args)
        if "--gpu" in args:
            env["PEN_GPU_SURFACE_LOG"] = "1"
        command = [str(exe), *args]
        if wine:
            # Wine removes inherited SDL driver overrides. Set them in
            # the Windows environment, keeping graphics on an isolated X server.
            lines = [f"set {key}={value}" for key, value in device.items()]
            rel = str(exe.relative_to(root)).replace("/", "\\")
            lines.append(f'"..\\{rel}" ' + subprocess.list2cmdline(args))
            (cwd / "run.cmd").write_bytes(("\r\n".join(lines) + "\r\n").encode("ascii"))
            command = ["wine", "cmd", "/q", "/d", "/c", "run.cmd"]
        if audio:
            (cwd / "output.raw").unlink(missing_ok=True)
        # A persistent Wine service can inherit the pipe after the
        # game exits. Read the file as soon as the game itself returns.
        with tempfile.TemporaryFile() as output:
            result = subprocess.run(command, cwd=cwd, env=env, stdout=output, stderr=output, timeout=90)
            output.seek(0)
            log = output.read()
        assert result.returncode == 0 and b"frames=" in log, log
        if "--gpu" in args:
            assert b"surface=" in log and b"rejected=0" in log, log
        if audio:
            samples = array.array("f", (cwd / "output.raw").read_bytes())
            assert samples and max(samples) > 0.01, (len(samples), log)
            if audio == "voice":
                start = next(i for i, sample in enumerate(samples) if sample > 0.49)
                for i in range(1600):
                    gain = (1 if i < 800 else -1) * 0.25 * (1 + math.exp(-i / 960))
                    assert abs(samples[start + 2*i] - gain) < 0.000002, i
                    assert samples[start + 2*i + 1] == 0, i

    size = ("--size", "160x128")
    play("--headless", *size, "--frames", "4", "--screenshot", "off.png", "--record-input", "off.rec")
    assert (cwd / "off.rec").read_bytes() == (root / "linux.rec").read_bytes()
    play("--window", *size, "--fps", "60", "--frames", "4", "--screenshot", "live.png",
         "--record-input", "live.rec")
    play("--headless", *size, "--replay", "live.rec", "--screenshot", "replay.png")
    for image in ("off.png", "live.png", "replay.png"):
        assert (cwd / image).read_bytes() == (root / "linux.png").read_bytes(), image
    if gpu:
        play("--headless", "--gpu", *size, "--frames", "4", "--screenshot", "gpu.png", "--record-input", "gpu.rec")
        play("--window", "--gpu", *size, "--fps", "60", "--frames", "4", "--screenshot", "device.png")
        assert (cwd / "gpu.rec").read_bytes() == (root / "linux.rec").read_bytes()
        assert (cwd / "gpu.png").read_bytes() == (cwd / "device.png").read_bytes()
        print(f"[PASS] {platform} WebGPU recording and offscreen/SDL pixels")
    for audio in ("voice", "opus"):
        play("--game", "../" + audio, "--window", "--size", "64x64", "--fps", "60", "--frames", "20",
             "--record-input", "audio.rec", audio=audio)
        rows = [e for frame in recorded_events(cwd / "audio.rec") for e in frame if e[0] == 14 and e[1] == 42]
        name = bytes(int(x) for row in rows for x in row[2:] if x)
        assert name.startswith(b"windows" if windows else b"macos"), name
    print(f"[PASS] {platform} packaged player, SDL, Linux pixels and recording, replay, platform, PCM and Opus")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["prepare", "run", "both"])
    parser.add_argument("platform", choices=TARGETS)
    parser.add_argument("root", type=Path)
    parser.add_argument("--gpu", action="store_true")
    args = parser.parse_args()
    if args.mode != "run":
        prepare(args.root.resolve(), args.platform, args.gpu)
    if args.mode != "prepare":
        run(args.root.resolve(), args.platform, args.gpu)
