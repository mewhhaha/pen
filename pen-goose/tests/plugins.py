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
