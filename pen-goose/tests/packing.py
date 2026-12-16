"""Exercise the package builder through the public CLI and shipped player."""
import json
from pathlib import Path
import struct
import tarfile
import zlib

from mesh import prepare_mesh
from packed import instance_recipe
from player_packets import CAPTURE, compare_capture, packet_reference


def check_packing(tmp, run, pen):
    tmp = Path(tmp)
    game = tmp / "shipping"
    prepare_mesh(game)
    assets = game / "assets"
    quad = json.loads((assets / "quad.mesh.json").read_text())
    quad["lods"] = [{"indices": [0, 1, 2], "error": 1.5}]
    quad["morphs"] = [{"positions": [-0.25, 0, 0] * 4}]
    quad["clips"] = [{"name": "idle", "duration": 1, "channels": [
        {"node": 0, "path": "rotation", "interpolation": "linear", "times": [0, 1],
         "values": [0, 0, 0, 1, 0, 0, 1, 0]}]}]
    (assets / "quad.mesh.json").write_text(json.dumps(quad))
    base = {k: quad[k] for k in ("positions", "normals", "uvs", "indices")}
    for name, mesh in [("blades", instance_recipe(base)), ("colors", {**base, "colors": [1]*16})]:
        (assets / (name + ".mesh.json")).write_text(json.dumps(mesh))
    catalog = json.loads((assets / "catalog.json").read_text())
    catalog["meshes"].extend(["blades.mesh.json", "colors.mesh.json"])
    (assets / "catalog.json").write_text(json.dumps(catalog))
    (assets / "draft.mesh.json").write_text("unfinished geometry")
    (assets / "draft.png").write_bytes(b"unused")
    (assets / "saved.json").write_text('{"format":"opaque"}')
    (assets / "captions.json").write_text("{}")
    (assets / "sketch.bin").write_bytes(b"custom file")
    (assets / "parts").mkdir()
    (assets / "parts" / "color.wgsl").write_text('#include "../mix.wgsl"')
    (assets / "mix.wgsl").write_text("const strength = 1.0;")
    with (assets / "mesh.wgsl").open("a") as f:
        f.write('\n//#include "parts/color.wgsl"\n/*\n#include "unused.wgsl"\n*/\n')
    (assets / "unused.wgsl").write_text("unreachable")
    # Use a valid Wasm custom section to name a file outside the JSON graph.
    (assets / "extra.png").write_bytes((assets / "orm.png").read_bytes())
    with (game / "game.wasm").open("ab") as f:
        f.write(b"\x00\x0a\x09extra.png")
    dest = tmp / "shipped"
    archive = tmp / "player.tar"
    run([pen, "build", "--no-optimize", "--game", str(game), "--out", str(archive)])
    with tarfile.open(archive) as t:
        t.extractall(dest, filter="data")
    files = dest / "game/assets"
    missing = {f.relative_to(assets).as_posix() for f in assets.rglob("*")
               if f.is_file() and not (files / f.relative_to(assets)).exists()}
    assert missing == {"draft.png", "draft.mesh.json", "unused.wgsl"}, missing
    hints = json.loads((files / "scenes.json").read_text())["scenes"]["main.scene"]
    assert hints["frames"] == 60 and hints["samples"] == 4 and hints["sounds"] == []
    assert hints["assets"][:3] == [["material", "mesh.material.json"], ["shader", "mesh.wgsl"],
                                   ["mesh", "quad.mesh.json"]], hints
    assert (assets / "quad.mesh.json").read_text() == json.dumps(quad)
    assert (dest / "game/game.wasm").read_bytes() == (game / "game.wasm").read_bytes()
    blob = (files / "quad.mesh.json").read_bytes()
    assert blob[:6] == b"PMSH\x02\x4e", blob[:16]
    data = zlib.decompress(blob[16:])
    assert struct.unpack_from("<I", blob, 8)[0] == len(data)
    assert data[:16] == struct.pack("<4sBBHII", b"PMSH", 1, 0x4e, 0, 4, 6)
    assert struct.unpack_from("<IIf", data, 16+4*32+12) == (1, 3, 1.5)
    for name in ("blades.mesh.json", "colors.mesh.json"):
        blob = (files / name).read_bytes()
        assert blob[:4] == b"PMRP"
        assert zlib.decompress(blob[8:]) == (assets / name).read_bytes()
    run([pen, "check", str(dest / "game")])
    before = tmp / "loose.png"
    run([pen, "run", str(game), "--frames", "2", "--shot", str(before)])
    run(["./pen", "--allow-files", ".", "--", "--frames", "2", "--shot", "installed.png"], cwd=dest)
    assert before.read_bytes() == (dest / "installed.png").read_bytes()
    # Existing PMSH and PMRP files must survive a second packaging pass unchanged.
    run([pen, "build", "--game", str(dest / "game"), "--out", str(archive)])
    with tarfile.open(archive) as t:
        for path in files.glob("*.mesh.json"):
            assert t.extractfile("game/assets/" + path.name).read() == path.read_bytes()
    print("[PASS] shipping graph, WGSL includes, literal Wasm references, skin, LODs, morphs and repackaging")


def check_publication(pen, project, compiled):
    """Build the same plugin checkout three ways, including failed replacements."""
    import subprocess

    def invoke(*args, failure=None, binary=pen):
        result = subprocess.run([binary, *args], cwd=project, text=True, capture_output=True, timeout=30)
        if failure is None:
            assert result.returncode == 0, result
        else:
            assert result.returncode != 0 and failure in result.stderr, result

    manifest = project / "pen.json"
    initial = manifest.read_bytes()
    config = json.loads(initial)
    config["game"] = {"name": "Sample Quest", "title": "Sample Quest!", "players": 2}
    config["reports"] = {"endpoint": "https://example.invalid/reports"}
    manifest.write_text(json.dumps(config))
    (project / "src/presets.json").write_text('{"default": []}')
    asset = project / "src/assets/unused.json"
    asset.write_text("{}")
    output = project / "dist/bundle"
    invoke("export", "--out", output)
    assert (output / "game.wasm").read_bytes() == compiled
    assert (output / "assets/unused.json").read_bytes() == b"{}"
    assert (output / "assets/scenes.json").is_file()
    assert json.loads((output / "game.json").read_text()) == config["game"]
    assert json.loads((output / "reports.json").read_text()) == config["reports"]
    assert json.loads((output / "presets.json").read_text()) == {"default": []}
    assert not (output / "src").exists() and not (output / "pen.json").exists()
    invoke("check", output)
    invoke("build", "--no-optimize")
    folder = project / ".pen/package"
    assert not (folder / "game/assets/unused.json").exists()
    assert (folder / "game/game.wasm").read_bytes() == compiled
    assert json.loads((folder / "game/game.json").read_text()) == config["game"]
    launcher = folder / config["game"]["name"]
    invoke("--frames", "2", "--shot", "first.png", binary=launcher)
    first = (folder / "first.png").read_bytes()
    captures = (project / "test files").resolve()
    captures.mkdir()
    steps = captures / "play.steps"
    steps.write_text(CAPTURE[2])
    packet_reference(pen, folder / "game", captures / "cli")
    invoke("packets", "--size=160x128", captures / "player", "--script-file", steps, "--frames", "4", binary=launcher)
    compare_capture(captures / "cli", captures / "player")
    flags = ("--headless", "--data", captures / "data", "--size=160x128")
    picture = captures / "outside.png"
    recording = captures / "run.penrec"
    invoke(*flags, "--script-file", steps, "--frames", "4", "--trace", captures / "live.trace",
           "--shot", picture, "--record-input", recording, binary=launcher)
    invoke(*flags, "--replay", recording, "--trace", captures / "replay.trace",
           "--screenshot", captures / "again.png", binary=launcher)
    assert (captures / "live.trace").read_bytes() == (captures / "replay.trace").read_bytes()
    assert picture.read_bytes() == (captures / "again.png").read_bytes()
    invoke(*flags, "--script", "bad-step", "--shot", picture, failure="bad-step", binary=launcher)
    assert picture.read_bytes() == (captures / "again.png").read_bytes()
    sentinel = folder / "data/progress"
    sentinel.parent.mkdir(exist_ok=True)
    sentinel.write_bytes(b"keep this")
    # Fail while staging after some files have already been written.
    config["reports"]["endpoint"] = "file:///ignored"
    manifest.write_text(json.dumps(config))
    invoke("build", failure="reports")
    assert sentinel.read_bytes() == b"keep this" and (folder / "first.png").read_bytes() == first
    config["reports"]["endpoint"] = "http://localhost:9000"
    manifest.write_text(json.dumps(config))
    invoke("build")
    assert sentinel.read_bytes() == b"keep this"
    assert not (folder / "first.png").exists()
    invoke("--frames", "2", "--shot", "next.png", binary=launcher)
    assert (folder / "next.png").read_bytes() == first
    assert not list((project / ".pen").glob(".pen-build-*"))

    alias = project / "alias"
    alias.symlink_to(project / "src", target_is_directory=True)
    for path in (project / "src/assets", project / "alias/anything", project / "dist/../src"):
        invoke("export", "--out", path, failure="overlaps")
    invoke("export", "--out", project.parent, failure="contains the checkout")
    assert asset.read_text() == "{}"
    alias.unlink()
    manifest.write_bytes(initial)
    print("[PASS] plugin export, named folder player, rebuild rollback, saves and checkout path protection")
