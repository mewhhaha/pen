"""Asset checks without a compiler, window, GPU or installed game."""
import json
from pathlib import Path
import re
import shutil
import struct

from images import gtex, png


def check_lints(tmp, run, pen):
    project = Path(tmp) / "lint-project"
    source = project / "src"
    assets = source / "assets"
    (assets / "parts").mkdir(parents=True)
    (source / "locales").mkdir()
    manifest = project / "pen.json"

    def settings(**values):
        manifest.write_text(json.dumps({
            "game": {"name": "lint", "title": "Lint", "players": 1},
            "compiler": {"plugin": "uninstalled"},
            "assets": {"lints": values},
        }))

    def lint(ok=False):
        result = run([pen, "check", "--project", str(project), "--assets-only"], check=ok)
        assert bool(result.returncode) != ok, result
        return result.stderr

    settings(maxTextureSize=256)
    (assets / "catalog.json").write_text(json.dumps({
        "meshes": [], "materials": ["stone.material.json"], "sounds": ["missing.wav", "song.ogg"],
    }))
    material = {
        "shader": "stone.wgsl", "texture": "stone.gtex", "normalTexture": "stone.ktx2",
        "color": [1, 1, 1, 1], "lighting": "lit", "fieldSource": "field.material.json",
    }
    (assets / "stone.material.json").write_text(json.dumps(material))
    (assets / "field.material.json").write_text(json.dumps(dict(material, fieldSource=None)))
    (assets / "parts/common.wgsl").write_text('//#include "math.wgsl"\n')
    (assets / "parts/math.wgsl").write_text("fn broken() -> f32 { return true; }")
    (assets / "stone.wgsl").write_text("""
        #include "parts/common.wgsl"
        @vertex fn vertex(@location(0) p: vec3f) -> @builtin(position) vec4f { return vec4f(p, 1.0); }
    """)
    (assets / "stone.gtex").write_bytes(gtex(1, 0, 512, 512, [bytes(512*512)]))
    (assets / "stone.ktx2").write_bytes(struct.pack(
        "<12s8I", b"\xabKTX 20\xbb\r\n\x1a\n", 145, 1, 512, 512, 0, 0, 1, 1) + bytes(36))
    (assets / "song.ogg").write_bytes(b"OggS" + bytes(22) + bytes([1, 30, 1]) + b"vorbis" + bytes(29))
    (assets / "parts/menu.png").write_bytes(png(4, 4, 8, 6, bytes(4*17)))
    (source / "text.json").write_text(json.dumps({
        "hello": "Hello {från}", "lines": ["Welcome"], "items": {"one": "Item", "other": "Items"},
    }))
    (source / "locales/sv.json").write_text(json.dumps({
        "hello": "Hej {gäst}", "lines": ["Välkommen", "Hej!"], "items": {"other": "Saker"},
    }))
    err = lint()
    for message in (
        "error: format: stone.wgsl", "error: format: song.ogg: Ogg Vorbis",
        "error: missing: missing.wav", "error: missing: stone.material.json: fieldSource",
        "warning: unused: parts/menu.png", "warning: mips: stone.ktx2",
        "warning: oversized: stone.gtex", "warning: oversized: stone.ktx2",
        'sv "hello": lacks {från}', 'sv "hello": has {gäst}', 'sv "items": no "one" form',
        'sv "lines.1": no such key',
    ):
        assert message in err, (message, err)
    assert "format: parts/" not in err and "mips: stone.gtex" not in err
    allow = {"format": ["song.ogg"], "locale": ["locales/*.json"], "missing": ["**"]}
    (assets / "parts/math.wgsl").write_text("fn value() -> f32 { return 1.0; }")
    settings(deny=["unused"], allow=allow, maxFileSize=200)
    err = lint()
    assert "error: unused: parts/menu.png" in err and "(maxFileSize)" in err, err
    settings(deny=["unused"], allow=dict(allow, unused=["**/*.png"]))
    assert "unused:" not in lint(ok=True)
    # A previous build can reach an asset by a literal program key.
    runtime = project / ".pen/runtime"
    runtime.mkdir(parents=True)
    (runtime / "game.wasm").write_bytes(b"\0asm\1\0\0\0\0\17\16parts/menu.png")
    settings(deny=["unused"], allow=allow)
    assert "unused:" not in lint(ok=True)
    settings(deny=["unknown"])
    assert "no lint unknown" in lint()
    print("[PASS] asset formats, shader dependencies, reachability, locale checks and lint policy")

    # A bad payload must consume exactly its own reply. Check diagnostics
    # after it, including a file too large for the native decoder's pipe.
    settings(allow=allow, maxTextureSize=256)
    (assets / "broken.gtex").write_bytes((assets / "stone.gtex").read_bytes()[:-1])
    (assets / "empty.mesh.json").write_bytes(b"")
    (assets / "rig.mesh.json").write_text('{"indices":[4,8,3]}')
    (assets / "bad.sound").write_text('{"pen_sound":1,"nodes":[]}')
    (assets / "large.gtex").write_bytes(b"GTEX" + bytes(8 * 1024 * 1024))
    (assets / "tone.sound").write_text(json.dumps(dict(
        pen_sound=1, rate=8000, frames=8000, crossfade=400, seed=81, peak=0.7,
        nodes=[dict(op="noise")])))

    def diagnostics(*cmd):
        result = run(["env", "VK_DRIVER_FILES=/nonexistent", *cmd, "check", "--project",
                      str(project), "--assets-only"], check=False)
        assert result.returncode == 1, result
        return result.stdout, re.sub(r"linted in \d+ ms", "linted", result.stderr)

    cli = Path(pen).with_name("pen-bin")
    local = diagnostics(str(cli), "--allow-files", "/", "--allow-env", "*", "--")
    for bad in ("broken.gtex", "empty.mesh.json", "rig.mesh.json", "large.gtex", "bad.sound"):
        assert f"error: format: {bad}:" in local[1], local
    assert "oversized: stone.gtex" in local[1] and "format: tone.sound" not in local[1], local
    assert diagnostics(pen) == local

    # An incremental CLI build can leave an incompatible helper installed.
    stale = Path(tmp) / "old-device"
    stale.mkdir()
    shutil.copy2(pen, stale / "pen")
    (stale / "pen-bin").symlink_to(cli.absolute())
    for lib in ("libwgpu_native.so", "libpen-gpu-callbacks.so"):
        (stale / lib).touch()
    (stale / "pen-gpu").write_text("#!/bin/sh\nexit 42\n")
    (stale / "pen-gpu").chmod(0o755)
    assert diagnostics(str(stale / "pen")) == local
    print("[PASS] identical CPU asset diagnostics with native, standalone and stale devices")
