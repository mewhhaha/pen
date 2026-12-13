"""Exercise the language plugin boundary independently of the bundled plugin."""
import json
import os
from pathlib import Path
import subprocess


def check_plugins(pen, tmp):
    root = Path(tmp) / "language"
    plugins = root / "plugins"
    plugins.mkdir(parents=True)
    manifest = root / "pen.json"
    settings = {"language": "λ", "x": [2, False]}
    protocol = {"opaque": [{"id": 2}]}
    project = {
        "compiler": {"plugin": "sample", "settings": settings},
        "plugins": {"sample": {"timeout": 1}},
        "protocol": protocol,
    }
    manifest.write_text(json.dumps(project, ensure_ascii=False))
    wat = Path(__file__).with_name("plugin.wat").read_text()
    wasm = plugins / "sample.wasm"

    def compile_wat(source):
        subprocess.run(["wat2wasm", "-", "-o", wasm], input=source, text=True, check=True)

    def invoke(*args, failure=None):
        result = subprocess.run([pen, "codegen", "--project", root, *args],
                                text=True, capture_output=True, timeout=15)
        if failure is None:
            assert result.returncode == 0, result.stderr
        else:
            assert result.returncode != 0 and failure in result.stderr, result

    compile_wat(wat)
    invoke("--check", failure="stale generated file")
    output = root / "gen"
    assert not output.exists()
    invoke()
    assert (output / "schema").read_bytes() == Path("protocol/schema.json").read_bytes()
    assert json.loads((output / "settings").read_text()) == settings
    assert json.loads((output / "extensions").read_text()) == protocol
    (output / "old").write_bytes(b"stale")
    invoke("--check", failure="gen/old")
    assert (output / "old").exists()
    invoke()
    assert not (output / "old").exists()
    invoke("--check")
    (output / "schema").write_bytes(b"keep")
    compile_wat(wat.replace("gen/settings", "../escape-me"))
    invoke(failure="invalid generated file path")
    assert (output / "schema").read_bytes() == b"keep"
    assert not (root.parent / "escape-me").exists()
    compile_wat(wat.replace("@0.4.0", "@0.3.0"))
    invoke(failure="missing export")
    compile_wat(wat.replace("i32.const 40 local.get", "(loop br 0) i32.const 40 local.get"))
    invoke(failure="deadline exceeded")
    print("[PASS] Wasm plugin selection, settings, post-return, freshness, paths, version and deadline")

    component = os.getenv("PEN_TEST_COMPONENT")
    if component:
        project["plugins"]["sample"] = {"wasm": str(Path(component).resolve())}
        project.pop("protocol")
        manifest.write_text(json.dumps(project))
        invoke()
        invoke("--check")
        assert (root / "pen/protocol.sq").stat().st_size > 1000
        print("[PASS] repository Squid component via pen:plugin/codegen@0.4.0")


def check_compiler(pen, tmp, game):
    project = Path(tmp) / "compiled with spaces"
    installed = Path(tmp) / "shared plugins"
    installed.mkdir()
    plugin = installed / "sample.wasm"
    manifest = project / "pen.json"
    subprocess.run([pen, "new", project, "--plugin", "sample", "--entry", "src/input.bin"], check=True)
    source = project / "src/input.bin"
    expected = Path(game).read_bytes()
    source.write_bytes(expected)
    subprocess.run(["wat2wasm", Path(__file__).with_name("compiler.wat"), "-o", plugin], check=True)

    def invoke(*args, failure=None):
        result = subprocess.run([pen, "compile", "--project", project, *args],
                                env={**os.environ, "PEN_PLUGINS": str(installed)},
                                text=True, capture_output=True, timeout=10)
        if failure is None:
            assert result.returncode == 0, result.stderr
        else:
            assert result.returncode != 0 and failure in result.stderr, result

    invoke()
    output = project / ".pen/runtime/game.wasm"
    assert output.read_bytes() == expected
    # An explicit checkout path wins over a working installed compiler.
    config = json.loads(manifest.read_text())
    config["plugins"] = {"sample": {"wasm": "custom.wasm"}}
    manifest.write_text(json.dumps(config))
    invoke(failure="custom.wasm")
    plugin.rename(project / "custom.wasm")
    invoke()
    source.write_bytes(b"\0asm\1\0\0\0")
    invoke(failure="missing Pen guest ABI")
    assert output.read_bytes() == expected
    source.unlink()
    invoke(failure="cannot read compiler entry")
    assert output.read_bytes() == expected
    print("[PASS] standalone Wasm compiler, entry import, close and last successful build")

    component = os.getenv("PEN_TEST_COMPONENT")
    if component:
        config = {"wasm": str(Path(component).resolve()), "timeout": 3}
        for program, failure in [(None, "program not granted"), ("/bin/false", "closed its output")]:
            if program:
                config["run"] = {"squidc": program}
            manifest.write_text(json.dumps({
                "compiler": {"plugin": "demo"}, "plugins": {"demo": config},
            }))
            invoke(failure=failure)
            assert output.read_bytes() == expected
        print("[PASS] Squid compiler grant denial and early process exit")
