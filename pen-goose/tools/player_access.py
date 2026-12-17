"""AccessKit's native adapters and the Goose event callbacks for SDL2."""
from hashlib import sha256
import subprocess
import zipfile

from player_libs import download


def access_device(args, cache, root, device, cc, goose):
    win = args.platform == "windows"
    lib = "accesskit.dll" if win else "libaccesskit.dylib"
    cb = "pen-access-callbacks.dll" if win else "libpen-access-callbacks.dylib"
    folder = {"windows": "windows/x86_64/msvc", "macos-arm64": "macos/arm64",
              "macos-x64": "macos/x86_64"}[args.platform]
    goose(args, device / "access_callbacks.goose", root / "access.c", host=True)
    if args.check:
        return ""
    options = ["-s"] if win else ["-Wl,-install_name,@rpath/" + cb]
    subprocess.run([*cc, "-O1", "-shared", *options, root / "access.c", "-o", root / cb], check=True)
    url = "https://github.com/AccessKit/accesskit-c/releases/download/0.24.0/accesskit-c-0.24.0.zip"
    digest = "648da01c966ad94aef91d15b3af3ffb1f988c137368608b441e3ca4e949cc186"
    with zipfile.ZipFile(download(cache, url, digest)) as bundle:
        name = "accesskit-c-0.24.0/"
        binary = bundle.read(f"{name}lib/{folder}/shared/{lib}")
        notices = [bundle.read(name + f) for f in ("LICENSE-MIT", "LICENSE-APACHE", "LICENSE.chromium")]
    (args.out / lib).write_bytes(binary)
    (args.out / "LICENSE.ACCESSKIT").write_bytes(b"\n".join(notices))
    callbacks = root / cb
    identity = sha256(binary).hexdigest() + sha256(callbacks.read_bytes()).hexdigest()
    callbacks.replace(args.out / cb)
    return identity
