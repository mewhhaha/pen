"""Use the cross-built development tools from an unrelated checkout on the target OS."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def prepare_cli(root, tools):
    from test_pen_goose import make_squid_tests_wasm
    dist = root / "developer tools"
    dist.mkdir()
    for path in tools.iterdir():
        if path.is_file() and path.suffix != ".wasm":
            shutil.copy2(path, dist)
    plugins = dist / "plugins"
    plugins.mkdir()
    for source, output in [("compiler.wat", "sample.wasm"), ("plugin.wat", "squid.wasm")]:
        subprocess.run(["wat2wasm", Path(__file__).with_name(source), "-o", plugins / output], check=True)
    for i in range(3):
        make_squid_tests_wasm(dist / f"suite {i}.wasm", fail=i == 1, export=f"example_{i}",
                              label=f"check example_{i}")


def run_cli(root, platform, executable, source):
    win = platform == "windows"
    wine = win and sys.platform != "win32"
    tools = root / "developer tools"
    cli = tools / ("pen.exe" if win else "pen")
    env = dict(os.environ, PEN_STEAM="0", PEN_KERNELS="0", SDL_AUDIODRIVER="dummy", SDL_VIDEODRIVER="dummy")
    for key in ("PEN_PLUGINS", "PEN_TEST_PLAN", "PEN_WTIME_AOT", "PEN_GUEST_AOT", "PEN_PROJECT", "PEN_SQUID"):
        env.pop(key, None)

    def invoke(*args, program=cli, fail=False):
        command = (["wine"] if wine else []) + [str(program), *args]
        with tempfile.TemporaryFile() as output:
            result = subprocess.run(command, cwd=cwd, env=env, stdout=output, stderr=output, timeout=300)
            output.seek(0)
            text = output.read().decode(errors="replace")
        assert (result.returncode != 0) == fail, (command, result.returncode, text)
        return text

    # CI extracts the fixtures inside the repository. Pen rejects exports
    # into checkout sources, so give the developer a separate workspace.
    with tempfile.TemporaryDirectory(prefix="local build ") as work:
        cwd = Path(work)
        # Discovery must stop at a drive root even if the native compiler
        # is missing. Scaffolding only needs the Wasm code generator.
        if not any((parent / "squid-lang").exists() for parent in cwd.parents):
            assert "pass --squid" in invoke("new", "missing", "--plugin", "squid", fail=True)
        compiler = Path("squid-lang/compiler-goose/build") / ("squidc-goose.exe" if win else "squidc-goose")
        (cwd / compiler.parent).mkdir(parents=True)
        (cwd / compiler).touch()
        (cwd / "squid-lang/std").mkdir()
        (cwd / "squid-lang/std/prelude.sq").touch()
        invoke("new", "starter", "--plugin", "squid")
        manifest = json.loads((cwd / "starter/pen.json").read_text())
        assert manifest["plugins"]["squid"]["run"]["squidc"] == "../" + compiler.as_posix()
        assert (cwd / "starter/gen/schema").read_bytes()
        project = "sample project"
        invoke("new", project, "--plugin", "sample", "--entry", "src/input.bin")
        game = cwd / project
        shutil.copyfile(source / "game.wasm", game / "src/input.bin")
        shutil.copytree(source / "assets", game / "src/assets", dirs_exist_ok=True)
        invoke("compile", "--project", project)
        module = game / ".pen/runtime/game.wasm"
        assert module.read_bytes() == (source / "game.wasm").read_bytes()
        # A compiler failure must leave the last runnable result intact.
        (game / "src/input.bin").write_bytes(b"bad module")
        invoke("compile", "--project", project, fail=True)
        assert module.read_bytes() == (source / "game.wasm").read_bytes()
        for i in range(3):
            shutil.copyfile(tools / f"suite {i}.wasm", cwd / f"suite {i}.wasm")
        # Disable implicit selection to exercise both engines on the
        # same modules and verify that explicit --aot takes precedence.
        env["PEN_WTIME_AOT"] = "0"
        for mode in ([], ["--aot"]):
            log = invoke("test-guest", *mode, "--jobs", "2", *(f"suite {i}.wasm" for i in range(3)), fail=True)
            assert "5 passed, 1 failed" in log, log
            order = [log.index(f"example_{i}") for i in range(3)]
            assert order == sorted(order), log
        del env["PEN_WTIME_AOT"]

        # A developer can edit a large test module and then revert it
        # without changing its name or the active filter. Each invocation
        # must run the code currently on disk, including the failing edit.
        current = cwd / "active tests.wasm"
        padding = b"\x00\x80\x80\x08" + bytes(128 * 1024)  # empty-name custom section
        for i in (0, 1, 0):
            current.write_bytes((cwd / f"suite {i}.wasm").read_bytes() + padding)
            log = invoke("test-guest", "--aot", "--filter", "example", current.name, fail=i == 1)
            assert f"{1-i} passed, {i} failed" in log, log

        args = ["--headless", "--frames", "4", "--size", "160x128", "--screenshot", "shot.png",
                "--record-input", "input.rec"]

        def verify():
            for name, reference in [("shot.png", "linux.png"), ("input.rec", "linux.rec")]:
                assert (cwd / name).read_bytes() == (root / reference).read_bytes(), name
                (cwd / name).unlink()

        play = ["run", "--game", f"{project}/.pen/runtime", "--assets", f"{project}/src/assets", *args]
        invoke(*play)
        verify()
        invoke(*play, "--aot")
        verify()
        # The target CLI must discover its own player and link the guest for
        # the running architecture, including Intel under Rosetta.
        shutil.copytree(source, cwd / "bundle")
        build = ["build", "--no-optimize", "--aot", "--game", "bundle", "--out", "export"]
        invoke(*build, "--store", "versions")
        player = executable(cwd, platform)
        assert (player.parent / ("guest.dll" if win else "libguest.dylib")).is_file()
        # Both the installed player and the store must match the published digest.
        manifest = cwd / "export/game/files.json"
        original = manifest.read_bytes()
        key = player.relative_to(cwd / "export").as_posix()
        row = next(item for item in json.loads(original)["files"] if item["path"] == key)
        digest = row["digest"]
        for path in (player, cwd / "versions/objects" / digest[:2] / digest):
            actual = hashlib.sha256()
            with path.open("rb") as stream:
                while block := stream.read(1024 * 1024):
                    actual.update(block)
            assert actual.hexdigest() == digest
        device = tools / ("pen-window.exe" if win else "pen-window")
        # The temporary workspace can be on a different Windows drive.
        shutil.copy2(device, cwd / device.name)
        assert "incompatible Goose player" in invoke(*build, "--runtime", device.name, fail=True)
        assert manifest.read_bytes() == original
        invoke(*args, "--aot", program=player)
        verify()
    print(f"[PASS] {platform} CLI plugin, failed rebuild, parallel test workers, VM, AOT and local package")
