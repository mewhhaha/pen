"""Verify the installed folder independently of either patch encoder."""
from hashlib import sha256
import json
from pathlib import Path
import random
import shutil
import subprocess
import zlib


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

    check_streams(Path(pen).resolve(), Path(tmp) / 'large patches', rust)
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


def check_streams(pen, root, rust=None):
    """Use independent zlib and v1 encoders for data spanning several file reads."""
    root.mkdir()
    chunk = 4 << 20
    random_bytes = random.Random(818).randbytes
    old = random_bytes(2 * chunk)
    changed = random_bytes(chunk + 37) + old[chunk + 37:]
    # A compressed block, then an incompressible block, then a short tail.
    texture = b"\xff" * chunk + random_bytes(chunk) + b"EOF"

    def version(directory, data, extra=False):
        files = {"game/game.wasm": b"fixture", "pen": b"fixture", "game/audio": data}
        if extra:
            files["game/texture"] = texture
        (directory / "game").mkdir(parents=True)
        rows = []
        digest = sha256(b"pen package 1\n")
        for path, content in sorted(files.items()):
            (directory / path).write_bytes(content)
            h = sha256(content).hexdigest()
            digest.update(f"{path} {h} {len(content)} 0\n".encode())
            rows.append(dict(path=path, digest=h, size=len(content)))
        value = dict(game="fixture", files=rows, version=digest.hexdigest())
        (directory / "game/files.json").write_text(json.dumps(value))
        return value

    def apply(tool, patch, name):
        target = root / name
        shutil.copytree(root / "old", target)
        subprocess.run([tool, "apply", patch, target], check=True, timeout=90, capture_output=True)
        assert manifest(target)["version"] == after["version"]

    before = version(root / "old", old)
    after = version(root / "new", changed, True)
    patch = root / "update.patch"
    subprocess.run([pen, "patch", "old", "new", "--out", patch.name], cwd=root,
                   check=True, timeout=90, capture_output=True)
    assert not list(root.glob(".pen-patch-*"))
    raw = patch.read_bytes()
    start = 20 + int.from_bytes(raw[12:20], "little")
    rows = json.loads(raw[20:start])["files"]
    coded = {r["how"]: raw[start+r["at"]:start+r["at"]+r["length"]] for r in rows if "length" in r}
    assert chunk < len(coded["delta"]) < chunk + 4096
    assert chunk < len(coded["whole"]) < chunk + 65536
    assert zlib.decompress(coded["whole"]) == texture
    apply(pen, patch, "goose")
    if rust:
        apply(rust, patch, "rust")

    def varint(n):
        return bytes([n]) if n < 128 else bytes([128 | (n & 127)]) + varint(n >> 7)

    # The first literal ends two bytes before a 4 MiB flush boundary.
    # Split the next command in the middle of its multi-byte copy offset.
    split = chunk - 7
    edited = changed[:split] + old[split:]
    other = version(root / "other", edited, True)
    delta = (b"\x01" + varint(split) + changed[:split] +
             b"\x00" + varint(split) + varint(len(old) - split))
    copy = zlib.compress(delta, level=0)
    whole = zlib.compress(texture, level=6)
    instructions = [
        dict(path="pen", how="keep"), dict(path="game/game.wasm", how="keep"),
        dict(path="game/audio", how="delta", base="game/audio", at=0, length=len(copy)),
        dict(path="game/texture", how="whole", at=len(copy), length=len(whole)),
    ]
    header = json.dumps({"from": before["version"], "to": other, "files": instructions}).encode()
    payload = b"PENPATCH\x01\0\0\0" + len(header).to_bytes(8, "little") + header + copy + whole
    target = root / "old"
    patch.write_bytes(payload[:-1] + bytes([payload[-1] ^ 1]))
    result = subprocess.run([pen, "apply", patch, target], capture_output=True, timeout=90)
    assert result.returncode and b"game/texture" in result.stderr, result.stderr
    assert manifest(target) == before and not list(root.glob(".pen-build-*"))
    patch.write_bytes(payload)
    subprocess.run([pen, "apply", patch, target], check=True, timeout=90, capture_output=True)
    assert manifest(target)["version"] == other["version"]
    print("[PASS] large patches, mixed compression, split copy, late checksum failure and retry")
