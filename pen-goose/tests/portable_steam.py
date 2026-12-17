"""Use the SDK stand-in only in an isolated copy of the packaged player."""
from pathlib import Path
import shutil
import subprocess
import tempfile

from steam_cases import steam_answers, steam_guest, workshop_answers, workshop_guest, workshop_scenes


def library(platform):
    return "steam_api64.dll" if platform == "windows" else "libsteam_api.dylib"


def prepare_steam(root, platform):
    for name, create in (("stats", steam_guest), ("workshop", workshop_guest)):
        game = root / name
        (game / "assets").mkdir(parents=True)
        (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
        create(game)
    target = {"windows": "x86_64-windows-gnu", "macos-x64": "x86_64-macos.11.0",
              "macos-arm64": "aarch64-macos.11.0"}[platform]
    with tempfile.TemporaryDirectory(dir=root) as scratch:
        # Keep linker side files out of the test artifact.
        output = Path(scratch) / library(platform)
        subprocess.run(["zig", "cc", "-target", target, "-O1", "-g0", "-fno-sanitize=all", "-shared",
                        Path(__file__).with_name("steam_fixture.c"), "-o", output], check=True)
        output.rename(root / library(platform))


def steam_player(root, platform, source):
    dest = root / "steam-player"
    dest.mkdir(exist_ok=True)
    names = (["pen-window.exe", "SDL2.dll", "libopusfile-0.dll"] if platform == "windows" else
             ["pen-window", "SDL2", "libopusfile.dylib"])
    for filename in [*names, source.name]:
        shutil.copy2(source.parent / filename, dest / filename)
    shutil.copy2(root / library(platform), dest / library(platform))
    return dest / source.name


def check_steam(play, cwd):
    args = ("--window", "--game", "../stats", "--mute", "--size", "64x64",
            "--data", "stats-data", "--frames", "3", "--record-input", "steam.rec")
    log = cwd / "steam.log"
    log.unlink(missing_ok=True)
    settings = dict(PEN_STEAM="1", SteamAppId="123456789", PEN_TEST_LOG=log.name)
    launch = dict(settings, PEN_STEAM_APP_ID="123456789")
    play(*args, mock=dict(launch, PEN_TEST_RESTART="1"))
    assert log.read_text().splitlines() == ["restart"]
    log.unlink()
    play(*args, mock=launch)
    calls = log.read_text(encoding="utf-8").splitlines()
    assert calls[0] == "restart", calls
    steam_answers(cwd / "steam.rec", calls[1:], True)
    log.unlink()
    data, scene, original, installed = workshop_scenes(cwd)
    settings["PEN_TEST_WORKSHOP"] = "."
    args = ("--game", "../workshop", "--mute", "--size", "64x64", "--data", data.name)
    play("--window", *args, "--frames", "4", "--record-input", "workshop.rec", mock=settings)
    calls = log.read_text(encoding="utf-8").splitlines()
    workshop_answers(cwd / "workshop.rec", calls, scene, installed)
    log.unlink()
    scene.write_bytes(original)
    play("--headless", *args, "--replay", "workshop.rec", mock=settings)
    assert not log.exists() and scene.read_bytes() == original
    print("[PASS] local SDK fixture, restart, stats, input, Workshop callbacks and offline replay")
