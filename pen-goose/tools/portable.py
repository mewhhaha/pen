"""Cross-link a Goose player or development CLI compiled to machine code by the pinned wtime."""
from hashlib import sha256
from pathlib import Path
import argparse
import fcntl
import os
import shutil
import subprocess
import tempfile

import native_c
from player_libs import opus_device, sdl_device
from player_access import access_device
from player_gpu import gpu_window


PEN = Path(__file__).resolve().parents[1]
PORT = PEN / "platform" / "portable"
CACHE = PEN / "toolchain" / "portable"
TARGETS = {"windows": "x86_64-windows-gnu", "macos-arm64": "aarch64-macos.11.0", "macos-x64": "x86_64-macos.11.0"}


def machine_code(args, code, cc, module):
    """Emit wtime's own machine code and wrap it for the platform linker."""
    code.mkdir()
    arch = TARGETS[args.platform].split("-")[0]
    subprocess.run([args.compiler, "--allow-files", "/", "--", arch, module.resolve(), code.resolve()], check=True)
    for name in ("process.c", "process.S", "memory.h"):
        shutil.copy(PORT / name, code)
    return assemble(code, cc, ["process.c", "process.S"])


def assemble(code, cc, names):
    """Compile the files that wrap guest.bin."""
    # Zig's cache does not notice a change in a file named by .incbin.
    digest = "-DGUEST_" + sha256((code / "guest.bin").read_bytes()).hexdigest()
    files = []
    for name in names:
        files.append(code / (name + ".o"))
        subprocess.run([*cc, digest, "-O2", "-c", name, "-o", files[-1].resolve()], cwd=code, check=True)
    return files


def goose(args, src, dest, host=False):
    if args.check:
        subprocess.run([args.goosew, "--check", src], check=True)
        return
    flags = ["--shared", "--standalone"] if host else []
    native_c.translate(args.goosew, src, dest, ["-O1", *flags])


def link(args, root, cc, files, role, mark=""):
    windows = args.platform == "windows"
    name = role + (".exe" if windows else "")
    stack = ["-s", "-Wl,--stack,67108864"] if windows else ["-Wl,-stack_size,0x4000000"]
    binary = root / name
    subprocess.run([*cc, "-O1", *files, *stack, "-o", binary], check=True)
    if mark.encode() not in binary.read_bytes():
        raise ValueError(f"{name} lost its source stamp")
    binary.replace(args.out / name)


def device_sources(root, platform, windows):
    # The window loop uses the same SDL ABI and wire protocol on all three
    # systems. Only shared library names and the OS entry point change.
    names = {
        'import engine from "../platform/native";': "import engine;",
        "libaccesskit.so": "accesskit.dll" if windows else "@executable_path/libaccesskit.dylib",
        "libpen-access-callbacks.so": "pen-access-callbacks.dll" if windows else "@executable_path/libpen-access-callbacks.dylib",
        "libwgpu_native.so": "wgpu_native.dll" if windows else "@executable_path/libwgpu_native.dylib",
        "libpen-gpu-callbacks.so": "pen-gpu-callbacks.dll" if windows else "@executable_path/libpen-gpu-callbacks.dylib",
        "./guest.so": "guest.dll" if windows else "@executable_path/libguest.dylib",
        "libpen-aot-callback.so": "pen-aot-callback.dll" if windows else "@executable_path/libpen-aot-callback.dylib",
        "libc.so.6": "ucrtbase.dll" if windows else "libSystem.B.dylib",
        "libSDL2-2.0.so.0": "SDL2.dll" if windows else "@executable_path/SDL2",
        "libopusfile.so.0": "libopusfile-0.dll" if windows else "@executable_path/libopusfile.dylib",
        "libsteam_api.so": "steam_api64.dll" if windows else "@executable_path/libsteam_api.dylib",
    }
    folder = root / "device"
    folder.mkdir()
    for src in [*(PEN / "src").glob("*.goose"), *(PORT / "access").glob("*.goose")]:
        text = src.read_text()
        for lib, target in names.items():
            text = text.replace(lib, target)
        (folder / src.name).write_text(text)
    shutil.copy(PEN / "platform" / "native" / "engine.goose", folder)
    shutil.copy(PORT / "player_stamp.goose", folder)
    for src in platform.glob("*.goose"):
        shutil.copy(src, folder)
    return folder


def guest_emitter(args, root, cc):
    # Ship the same decoder, validator and code generators as the pinned
    # wtime-aot. Zig or the system compiler links the resulting library.
    path = root / "wtime"
    subprocess.run(["bash", PEN / "wtime.sh", args.goosew, "--stage", path], check=True)
    src = path / "src" / "emit.goose"
    if args.check:
        subprocess.run([args.goosew, "--check", src], check=True)
        return
    module = root / "emit.wasm"
    subprocess.run([args.goosew, src, "--target", "wasm-direct", "--wasm-bundled-host", "--wasm-memory64",
                    "--wasm-max-pages", "4718592", "--wasm-fixed-regions", "-O2", "-o", module], check=True)
    goose(args, root / "host" / "emit_host.goose", root / "emit.c", host=True)
    objects = machine_code(args, root / "emit", cc, module)
    link(args, root, cc, [root / "emit.c", *objects], "wtime-emit")


def guest_device(args, root, device, cc):
    win = args.platform == "windows"
    cb = "pen-aot-callback.dll" if win else "libpen-aot-callback.dylib"
    goose(args, device / "aot_callback.goose", root / "callback.c", host=True)
    identity = f"pen-goose-guest-v1:{args.stamp}"
    if not args.check:
        extra = ["-s"] if win else ["-Wl,-install_name,@rpath/" + cb]
        subprocess.run([*cc, "-O1", "-shared", *extra, root / "callback.c", "-o", root / cb], check=True)
        identity += sha256((root / cb).read_bytes()).hexdigest()
    (device / "version.txt").write_text(identity)
    src = device / "guest_aot.goose"
    goose(args, src, root / "guest.c")
    if not args.check:
        link(args, root, cc, [root / "guest.c"], "pen-guest", identity)
        (root / cb).replace(args.out / cb)


def toolchain(target):
    jobs = max(1, int(os.getenv("PEN_PORTABLE_JOBS", "4")))
    return ["zig", "cc", "-target", TARGETS[target], "-g0", "-DNDEBUG", "-fno-sanitize=all",
            "-fno-strict-aliasing", "-ffp-contract=off"], jobs


def build(args, root):
    windows = args.platform == "windows"
    platform = PORT / ("windows" if windows else "macos")
    cc, jobs = toolchain(args.platform)
    host = root / "host"
    host.mkdir()
    for src in PORT.glob("*.goose"):
        if src.name != "emit.goose":
            shutil.copy(src, host)
    shutil.copy(platform / "transport.goose", host)
    shutil.copy(PEN / "src" / "cli.goose", host)
    shutil.copy(PEN / "src" / "sha256.goose", host)
    shutil.copy(PEN / "src" / "binary_copy.goose", host)
    shutil.copy(args.sources / "types" / "decimal.goose", host)
    role = "cli" if args.cli else "player"
    mark = f"pen-goose-{role}-v1:{args.stamp}"
    (host / "version.txt").write_text(mark)
    (host / "build_mode.goose").write_text(f"const BUILD_CLI: bool = {str(args.cli).lower()};\n")
    family = "windows" if windows else "macos"
    (host / "platform.txt").write_text(f"{family} {TARGETS[args.platform].split('-')[0]}")
    goose(args, host / "native.goose", root / "host.c", host=True)
    if args.desktop or args.guest_aot or args.network:
        device = device_sources(root, platform, windows)
    if args.network:
        socket = f"pen-goose-socket-v1:{args.stamp}"
        (device / "version.txt").write_text(socket)
        goose(args, device / "socket_device.goose", root / "socket.c")
        if not args.check:
            link(args, root, cc, [root / "socket.c"], "pen-socket", socket)
    if args.guest_aot:
        if args.cli:
            guest_emitter(args, root, cc)
            (device / "version.txt").write_text(mark)
            goose(args, device / "test_aot.goose", root / "test.c")
            if not args.check:
                name = "test-aot.exe" if windows else "test-aot"
                flags = ["-s", "-Wl,--stack,67108864"] if windows else ["-Wl,-stack_size,0x4000000"]
                subprocess.run([*cc, "-O1", root / "test.c", *flags, "-o", root / name], check=True)
                (root / name).replace(args.out / name)
        else:
            guest_device(args, root, device, cc)
    if args.desktop:
        window = f"pen-goose-window-v1:{args.stamp}"
        window += access_device(args, CACHE, root, device, cc, goose)
        (device / "version.txt").write_text(window)
        goose(args, device / "window_device.goose", root / "window.c")
    if args.gpu:
        gpu_window(args, CACHE, root, device, cc, goose, link)
    if args.check:
        return
    objects = machine_code(args, root / "code", cc, args.out / ("pen.wasm" if args.cli else "player.wasm"))
    if args.desktop:
        CACHE.mkdir(parents=True, exist_ok=True)
        with (CACHE / ".lock").open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            sdl_device(CACHE, args.out, windows)
            opus_device(CACHE, args.out, cc, jobs, windows)
        link(args, root, cc, [root / "window.c"], "pen-window", window)
    link(args, root, cc, [root / "host.c", *objects], "pen" if args.cli else "player", mark)
    print(f"pen-goose: built {args.platform} {role} in {args.out}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("platform", choices=TARGETS)
    parser.add_argument("out", type=Path)
    parser.add_argument("goosew")
    parser.add_argument("sources", type=Path)
    parser.add_argument("stamp")
    parser.add_argument("--desktop", action="store_true")
    parser.add_argument("--guest-aot", action="store_true")
    parser.add_argument("--network", action="store_true")
    parser.add_argument("--gpu", action="store_true")
    parser.add_argument("--cli", action="store_true")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true")
    mode.add_argument("--compiler")
    args = parser.parse_args()
    if args.gpu:
        args.desktop = True
    with tempfile.TemporaryDirectory(dir=args.out) as tmp:
        build(args, Path(tmp))


if __name__ == "__main__":
    main()
