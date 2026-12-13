"""Verify the installed folder independently of either patch encoder."""
from hashlib import sha256
import json
from pathlib import Path
import random
import shutil
import subprocess


def manifest(directory):
    value = json.loads((directory / "game/files.json").read_bytes())
    version = sha256(b"pen package 1\n")
    actual_paths = {path.relative_to(directory).as_posix()
                    for path in directory.rglob("*") if path.is_file() and
                    path.relative_to(directory).parts[0] != "data"}
    actual_paths.remove("game/files.json")
    assert sorted(actual_paths) == [file["path"] for file in value["files"]]
    for entry in value["files"]:
        path = directory / entry["path"]
        content = path.read_bytes()
        digest = sha256(content).hexdigest()
        executable = bool(path.stat().st_mode & 0o111)
        assert digest == entry["digest"] and len(content) == entry["size"]
        assert executable == entry.get("executable", False)
        version.update(f'{entry["path"]} {digest} {len(content)} {int(executable)}\n'.encode())
    assert version.hexdigest() == value["version"]
    return value


def check_patches(pen, bundle, tmp, rust=None):
    def run(*args, fail=False):
        result = subprocess.run(args, text=True, capture_output=True, timeout=90)
        assert bool(result.returncode) == fail, (args, result.stderr, result.stdout)
        return result

    base = Path(tmp) / "game versions"
    source, first, second, store = (base / key for key in ["source", "first", "second", "store"])
    shutil.copytree(bundle, source)
    text = source / "text.json"
    letters = random.Random(217).randbytes(40960).hex()
    text.write_text(json.dumps({"dialogue": letters}))
    locales = source / "locales"
    locales.mkdir(exist_ok=True)
    (locales / "it.json").write_text('{"title":"Test"}')
    (locales / "de.json").write_text('{"title":"Test 2"}')
    run(pen, "build", "--game", source, "--out", first, "--store", store)
    old = manifest(first)
    text.write_text(json.dumps({"dialogue": letters[:40000] + "abc" + letters[40000:]}))
    (locales / "it.json").rename(locales / "en-GB.json")
    (locales / "de.json").unlink()
    (locales / "fr.json").write_text('{"title":"Essai"}')
    run(pen, "build", "--game", source, "--out", second, "--store", store)
    new = manifest(second)
    assert old["version"] != new["version"]
    patch = base / "game.patch"
    run(pen, "patch", first, second, "--out", patch)
    stored = base / "stored.patch"
    run(pen, "patch", old["version"][:12], new["version"], "--store", store, "--out", stored)
    blob = patch.read_bytes()
    assert blob[:12] == b"PENPATCH\x01\0\0\0" and blob == stored.read_bytes()
    header = json.loads(blob[20:20+int.from_bytes(blob[12:20], "little")])
    assert {f["how"] for f in header["files"]} == {"whole", "delta", "copy", "keep"}
    assert len(blob) < len(letters) // 4
    invalid = base / "truncated"
    invalid.write_bytes(blob[:-1])
    run(pen, "apply", invalid, first, fail=True)
    assert manifest(first) == old and not list(base.glob(".pen-build-*"))
    changed = first / "game/game.wasm"
    original = changed.read_bytes()
    changed.write_bytes(b"edited")
    run(pen, "apply", patch, first, fail=True)
    assert changed.read_bytes() == b"edited"
    changed.write_bytes(original)
    if rust:
        target = base / "rust"
        shutil.copytree(first, target)
        run(rust, "apply", patch, target)
        assert manifest(target) == new
        run(rust, "patch", old["version"][:14], second, "--store", store, "--out", stored)
        shutil.rmtree(target)
        shutil.copytree(first, target)
        run(pen, "apply", stored, target)
        assert manifest(target) == new
        print("[PASS] Rust applied Goose patch and Goose applied Rust patch")
    installed = base / "installed"
    shutil.copytree(first, installed)
    run(installed / "play", "apply", patch)
    assert manifest(installed) == new
    run(installed / "play", "--headless", "--frames", "2")
    user = first / "data/save"
    user.parent.mkdir(exist_ok=True)
    user.write_bytes(b"saved game")
    result = run(pen, "apply", patch, first)
    assert new["version"] in result.stderr
    assert manifest(first) == new and user.read_bytes() == b"saved game"
    run(pen, "apply", patch, first, fail=True)
    assert manifest(first) == new
    run(first / "play", "--frames", "2")
    print("[PASS] stored and folder patches, moves, deltas, failure rollback, saves and playback")
