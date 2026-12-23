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

from services import frame_header, kernel_context, make_guest, recorded_events
from player_packets import CAPTURE, compare_capture, packet_reference

TARGETS = {"windows": "x86_64-pc-windows-gnu", "macos-arm64": "aarch64-apple-darwin",
           "macos-x64": "x86_64-apple-darwin"}
NAME = "Gather Lab"
TITLE = "A & <B> 雪"


def untouched_game(game):
    """End a frame packet with zeros on a memory page that no code has used."""
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    lanes = [2, *frame_header()]
    used = 4 * (2 + max(i for i, lane in enumerate(lanes) if lane))
    assert used < 4 * (1 + len(lanes))
    start = 0x10000 - used
    make_guest(game, [], live_tick=f"""
      (memory.copy (i32.const {start}) (i32.const 64) (i32.const {used}))
      (local.set $reply (i32.const {start}))
    """)


def executable(root, platform):
    if platform == "windows":
        return root / "export" / f"{NAME}.exe"
    return root / "export" / f"{NAME}.app" / "Contents" / "MacOS" / NAME


def resources(root, platform):
    binary = executable(root, platform)
    return binary.parent if platform == "windows" else binary.parent.parent / "Resources"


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
    # Exercise the reference table used by Squid and both signed and
    # saturating conversions in the same game as the audio commands.
    make_guest(game, [(42, 3, 0, [0]*4, [])], buses=[bus], voices=[voice],
               declarations="(table 1 funcref) (table $cap 3 3 externref)", live_tick="""
      (table.set $cap (i32.const 2) (local.get 0))
      (if (ref.is_null (table.get $cap (i32.const 2))) (then unreachable))
      (if (i32.ne (i32.trunc_f64_s (f64.const -2147483648.75)) (i32.const -2147483648)) (then unreachable))
      (if (i64.ne (i64.trunc_sat_f32_u (f32.const inf)) (i64.const -1)) (then unreachable))
      (if (i32.trunc_sat_f64_s (f64.const nan)) (then unreachable))
      (if (i64.ne (i64.trunc_f32_u (f32.const -0.75)) (i64.const 0)) (then unreachable))
    """)


def prepare(root, platform, gpu, aot, network):
    from test_pen_goose import ensure_rust_guest_bundle, PEN_GOOSE
    root.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=root) as scratch:
        game = Path(ensure_rust_guest_bundle(scratch)[0])
        metadata = {"name": NAME, "title": TITLE}
        if network:
            metadata["players"] = 2
        (game / "game.json").write_text(json.dumps(metadata))
        pen = Path(PEN_GOOSE).resolve()
        target = TARGETS[platform]
        windows = platform == "windows"
        device = pen.parent / platform / ("pen-window.exe" if windows else "pen-window")
        player = pen.parent / platform / ("player.exe" if windows else "player")
        build = [pen, "build", "--no-optimize", "--game", game, "--desktop", "--out", root / "export"]
        options = ["--target", target] if platform != "macos-x64" else ["--runtime", player]
        if gpu:
            options.append("--gpu")
        if aot:
            options.append("--aot")
        if network:
            options.append("--network")
        if platform == "macos-arm64":
            options.append("--bundle-id=com.pen.gather")
        # Staging and storing the baseline player crosses 256 MiB in one command.
        store = Path(scratch) / "store"
        subprocess.run([*build, *options, "--store", store], check=True)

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
            key = row["digest"]
            assert (store / "objects" / key[:2] / key).stat().st_size == row["size"]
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
        dest = resources(root, platform)
        assert (dest / "game/game.wasm").read_bytes() == (game / "game.wasm").read_bytes()
        for filename in ("LICENSE.SDL2", "LICENSE.OPUS", "LICENSE.ACCESSKIT"):
            assert (dest / filename).stat().st_size > 100
        for name in ("accesskit", "pen-access-callbacks"):
            lib = name + ".dll" if windows else "lib" + name + ".dylib"
            assert (exe.parent / lib).is_file()
        if gpu:
            assert (dest / "LICENSE.WGPU").is_file()
            assert (exe.parent / ("wgpu_native.dll" if windows else "libwgpu_native.dylib")).is_file()
        if aot:
            digest = hashlib.sha256((game / "game.wasm").read_bytes()).hexdigest()
            assert (exe.parent / "module.sha256").read_text() == digest
            worker = "pen-guest.exe" if windows else "pen-guest"
            library = "guest.dll" if windows else "libguest.dylib"
            for filename in (worker, library):
                rel = (exe.parent / filename).relative_to(root / "export").as_posix()
                assert records[rel].get("executable", False) == (filename == worker)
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
        (game / "game.json").write_text(json.dumps(dict(metadata, title="Earlier title")))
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
        packet_reference(pen, game, root / "linux-packets")
    if windows:
        from accessibility import controls
        controls(root / "controls", writable=True)
    from portable_steam import prepare_steam
    prepare_steam(root, platform)
    audio_game(root, False)
    audio_game(root, True)
    if gpu:
        from mesh import oit_fixture
        oit_fixture(root / "weighted", 1, weighted=True)
    if aot:
        # These fixtures reuse the player binary. Keep only the changed
        # library and module identity for each guest in the test artifact.
        from guest_symbols import mapped_guest
        mapped = root / "mapped-trap"
        mapped_guest(mapped)
        kernel, _, _ = kernel_context(root)
        untouched = root / "untouched"
        untouched_game(untouched)
        fixtures = [root / "voice", kernel, mapped, untouched]
        if gpu:
            fixtures.append(root / "weighted")
        for fixture in fixtures:
            (fixture / "game.json").write_text(json.dumps({"name": NAME}))
            with tempfile.TemporaryDirectory(dir=root) as temp:
                dist = Path(temp)
                subprocess.run([pen, "build", "--no-optimize", "--game", fixture, "--out", dist / "export",
                                "--aot", "--target", target], check=True)
                for filename in (library, "module.sha256"):
                    shutil.copyfile(executable(dist, platform).parent / filename, fixture / filename)
    print(f"[PASS] {platform} layout, metadata, source/target checks, manifest, staging and patch with saves")


def run(root, platform, gpu, aot, network, movie):
    windows = platform == "windows"
    wine = windows and sys.platform != "win32"
    exe = executable(root, platform)
    if windows and not wine and os.environ.get("PEN_TEST_WINDOWS_UIA") == "1":
        from portable_access import check_uia
        check_uia(exe, root)
    cwd = root / "outside the app"
    cwd.mkdir(exist_ok=True)

    def play(*args, audio=None, refuse=None, workers=0, mock=None):
        device = dict(SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", PEN_KERNELS="0", PEN_STEAM="0",
                      SDL_AUDIODRIVER="disk" if audio else "dummy", SDL_DISKAUDIOFILE="output.raw")
        if workers:
            device.update(PEN_KERNELS="1", PEN_KERNEL_WORKERS=str(workers))
        env = os.environ.copy()
        for key in ("DISPLAY", "WAYLAND_DISPLAY", "SDL_DISKAUDIODELAY", "SteamAppId", "SteamGameId",
                    "PEN_STEAM_DEBUG", "PEN_STEAM_APP_ID", "PEN_TEST_RESTART", "PEN_TEST_REFUSE"):
            env.pop(key, None)
        if mock:
            assert exe.parent == root / "steam-player"
            device.update(mock)
        env.update(device)
        capturing = args[0] == "packets"
        if "--gpu" not in args and not capturing:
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
        if refuse:
            assert result.returncode and refuse in log and b"frames=" not in log, log
            return
        if capturing:
            assert result.returncode == 0 and b"wrote 4 frame packet pairs" in log, log
            return
        restarting = mock and mock.get("PEN_TEST_RESTART")
        assert result.returncode == 0 and (b"frames=" in log) == (not restarting), log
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
        return log

    size = ("--size", "160x128")
    play("packets", *CAPTURE, "--out=packet pairs")
    compare_capture(root / "linux-packets", cwd / "packet pairs")
    print(f"[PASS] {platform} packaged input, output, schema and snapshot match Linux")
    play("--headless", "--size=160x128", "--frames=4", "--screenshot=off.png", "--record-input=off.rec")
    assert (cwd / "off.rec").read_bytes() == (root / "linux.rec").read_bytes()
    play("--window", *size, "--fps", "60", "--frames", "4", "--screenshot", "live.png",
         "--record-input", "live.rec")
    play("--headless", *size, "--replay", "live.rec", "--screenshot", "replay.png")
    for image in ("off.png", "live.png", "replay.png"):
        assert (cwd / image).read_bytes() == (root / "linux.png").read_bytes(), image
    if gpu:
        rendered = play("--headless", "--gpu", *size, "--frames", "4", "--screenshot", "gpu.png", "--record-input", "gpu.rec")
        if not wine:
            assert (b" (Dx12)" if windows else b" (Metal)") in rendered, rendered
        play("--window", "--gpu", *size, "--fps", "60", "--frames", "4", "--screenshot", "device.png")
        assert (cwd / "gpu.rec").read_bytes() == (root / "linux.rec").read_bytes()
        assert (cwd / "gpu.png").read_bytes() == (cwd / "device.png").read_bytes()
        print(f"[PASS] {platform} WebGPU recording and offscreen/SDL pixels")
    if network:
        from portable_net import check_network
        check_network(exe, cwd, wine)
    if aot:
        # A restore starts the spare worker while the old one is still alive.
        play("--headless", *size, "--script", "down=ArrowRight wait=20 up=ArrowRight wait=4 rewind=21 resume wait=4",
             "--record-input", "restored.rec", "--screenshot", "restored.png")
        play("--headless", *size, "--replay", "restored.rec", "--screenshot", "restored-replay.png")
        assert (cwd / "restored.png").read_bytes() == (cwd / "restored-replay.png").read_bytes()
        play("--headless", "--game=../voice", "--frames", "1",
             refuse=b"packaged AOT library does not match game.wasm")
        print(f"[PASS] {platform} compiled guest, spare worker restore, replay and module identity")
        # Keep the exported game intact. Supply the audio fixtures with the
        # exact same player and devices, then run their own Squid module.
        test_dir = root / "audio-player"
        test_dir.mkdir(exist_ok=True)
        for file in exe.parent.iterdir():
            if file.is_file():
                fixture = root / "voice" / file.name
                shutil.copy2(fixture if fixture.exists() else file, test_dir / file.name)
        exe = test_dir / exe.name
        from portable_reports import check_reports
        check_reports(exe, root / "voice", cwd, wine)
    if movie:
        from portable_movie import check_movies
        check_movies(play, cwd)
    for audio in ("voice", "opus"):
        play("--game", "../" + audio, "--window", "--size", "64x64", "--fps", "60", "--frames", "20",
             "--record-input", "audio.rec", audio=audio)
        rows = [e for frame in recorded_events(cwd / "audio.rec") for e in frame if e[0] == 14 and e[1] == 42]
        name = bytes(int(x) for row in rows for x in row[2:] if x)
        assert name.startswith(b"windows" if windows else b"macos"), name

    def install_guest(name):
        if aot:
            for file in ("module.sha256", "guest.dll" if windows else "libguest.dylib"):
                shutil.copyfile(root / name / file, exe.parent / file)

    if gpu:
        from mesh import check_weighted_depth
        install_guest("weighted")
        play("--headless", "--game", "../weighted", "--gpu", "--size", "320x240",
             "--script", "shot=near shot=reverse", "--shots", ".")
        check_weighted_depth(cwd)
        print(f"[PASS] {platform} transparency favors the nearer surface in both draw orders")

    if aot:
        from netplay import digest
        install_guest("mapped-trap")
        play("--headless", "--game", "../mapped-trap", "--frames", "1",
             refuse=b"at src/world.sq:40:6")
        print(f"[PASS] {platform} compiled trap retained its caller's original source position")
        install_guest("untouched")
        play("--headless", "--game", "../untouched", "--frames", "3")
        print(f"[PASS] {platform} compiled guest sent a packet from memory it never wrote")
        install_guest("kernel-context")
        kernel_args = ("--game", "../kernel-context", "--size", "80x64", "--data", "worker-data", "--mute")
        # Each isolated interpreter adds nine to the first value of its own slice.
        # Wine can take more than a second to start the child processes.
        # The result and replay must agree regardless of the arrival frame.
        frames = "180" if wine else "60"
        for workers, expected in ((2, [42, 51, 55]), (3, [42, 51, 64])):
            live = play("--window", *kernel_args, "--fps", "60", "--frames", frames,
                        "--record-input", "workers.rec", workers=workers)
            events = [event for frame in recorded_events(cwd / "workers.rec")
                      for event in frame if event[0] in (13, 14)]
            assert (13, 0, 0, 12, 16) in events, (workers, events, live)
            at = events.index((13, 0, 0, 12, 16))
            assert [v for row in events[at+1:] for v in row[2:]][13:16] == expected, events
        replay = play("--headless", *kernel_args, "--replay", "workers.rec")
        assert digest(live.decode(errors="replace")) == digest(replay.decode(errors="replace"))
        print(f"[PASS] {platform} isolated kernel replies with two and three workers and headless replay")
    from portable_steam import check_steam, steam_player
    exe = steam_player(root, platform, exe)
    check_steam(play, cwd)
    print(f"[PASS] {platform} packaged player, SDL, Linux pixels and recording, replay, platform, PCM and Opus")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["prepare", "run", "both"])
    parser.add_argument("platform", choices=TARGETS)
    parser.add_argument("root", type=Path)
    parser.add_argument("--gpu", action="store_true")
    parser.add_argument("--aot", action="store_true")
    parser.add_argument("--cli", action="store_true", help="also test the desktop developer tools")
    parser.add_argument("--network", action="store_true")
    parser.add_argument("--movie", action="store_true")
    args = parser.parse_args()
    if args.mode != "run":
        prepare(args.root.resolve(), args.platform, args.gpu, args.aot, args.network)
        if args.cli:
            from test_pen_goose import PEN_GOOSE
            from portable_cli import prepare_cli
            prepare_cli(args.root.resolve(), Path(PEN_GOOSE).resolve().parent / args.platform)
    if args.mode != "prepare":
        if args.cli:
            from portable_cli import run_cli
            root = args.root.resolve()
            run_cli(root, args.platform, executable, resources(root, args.platform) / "game")
        run(args.root.resolve(), args.platform, args.gpu, args.aot, args.network, args.movie)
