"""Build the portable WebGPU window against the same release as Linux."""
from hashlib import sha256
from pathlib import Path
import shutil
import subprocess
import zipfile

from player_libs import download
from webgpu_abi import generate


WGPU = {
    "windows": ("windows-x86_64-gnu", "d471e3614733c1d4ddd61bfd19868356477d0d37bf531bf8c6cb64a7f579bd2a"),
    "macos-arm64": ("macos-aarch64", "a5797a37b1adf720bcd5dcffb291edbbd5b7b14be0a3874c28e6393a655a7a3e"),
    "macos-x64": ("macos-x86_64", "8e2f7378548ddd0e2cf21e7d864dda46e953f0af724855a33778b85ead206d41"),
}


def gpu_window(args, cache, root, device, cc, goose, link):
    win = args.platform == "windows"
    archive, digest = WGPU[args.platform]
    url = f"https://github.com/gfx-rs/wgpu-native/releases/download/v29.0.1.1/wgpu-{archive}-release.zip"
    lib = "wgpu_native.dll" if win else "libwgpu_native.dylib"
    cb = "pen-gpu-callbacks.dll" if win else "libpen-gpu-callbacks.dylib"
    with zipfile.ZipFile(download(cache, url, digest)) as bundle:
        for name in ("webgpu.h", "wgpu.h"):
            (root / name).write_bytes(bundle.read("include/webgpu/" + name))
        binary = bundle.read("lib/" + lib)
        if win:
            (root / "wgpu.dll.a").write_bytes(bundle.read("lib/libwgpu_native.dll.a"))
        (root / lib).write_bytes(binary)
    shaders = Path(__file__).resolve().parents[2] / "crates/pen-render/src/shaders"
    shutil.copyfile(shaders / "decode.wgsl", device / "decode.wgsl")
    abi = generate(root / "wgpu.h", (device / "gpu_native.goose").read_text())
    (device / "webgpu_abi.goose").write_text(abi)
    mark = f"pen-goose-window-gpu-v1:{args.stamp}"
    goose(args, device / "gpu_callbacks.goose", root / "callbacks.c", host=True)
    if args.check:
        goose(args, device / "window_gpu.goose", root / "gpu.c")
        return
    if win:
        options = ["-Wl,--out-implib," + str(root / "callbacks.dll.a")]
        libs = [root / "wgpu.dll.a", root / "callbacks.dll.a"]
    else:
        options = ["-Wl,-install_name,@rpath/" + cb]
        libs = [root / lib, root / cb, "-Wl,-rpath,@executable_path"]
    subprocess.run([*cc, "-O1", "-shared", *options, root / "callbacks.c", "-o", root / cb], check=True)
    # Bind both linked libraries to this exact player before system signing.
    identity = mark + sha256(binary).hexdigest() + sha256((root / cb).read_bytes()).hexdigest()
    (device / "version.txt").write_text(identity)
    goose(args, device / "window_gpu.goose", root / "gpu.c")
    link(args, root, cc, [root / "gpu.c", *libs], "pen-window-gpu", identity)
    for name in (lib, cb):
        (root / name).replace(args.out / name)
    shutil.copyfile(Path(__file__).resolve().parents[1] / "LICENSE.WGPU", args.out / "LICENSE.WGPU")
