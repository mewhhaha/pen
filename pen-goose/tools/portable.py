"""Cross-link a Goose player or development CLI translated by the pinned Goose wtime-aot."""
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
from pathlib import Path
import argparse
import fcntl
import os
import re
import shutil
import subprocess
import tempfile

from player_libs import opus_device, sdl_device
from player_access import access_device
from player_gpu import gpu_window


PEN = Path(__file__).resolve().parents[1]
PORT = PEN / "platform" / "portable"
CACHE = PEN / "toolchain" / "portable"
TARGETS = {"windows": "x86_64-windows-gnu", "macos-arm64": "aarch64-macos.11.0", "macos-x64": "x86_64-macos.11.0"}


# LLVM spends minutes on the generated _start and the two session
# specializations. This bound applies to each body and its wrappers.
LARGE_FUNCTION = 2_000_000


def units(source):
    """Split only at complete functions. Each outlined body stays with its wrappers."""
    yield source / "sh0.c"
    yield source / "rt_exports.c"
    code = (source / "sc0.c").read_bytes()
    boundary = re.compile(rb'(?m)^(?:#include "f\d+_st.h"\n)?static (?:NOINLINE )?uint8_t body\d+\(')
    # Keep unusually large functions in their own translation units.
    # This leaves neighbouring hot functions eligible for optimization
    # regardless of the order in which the guest was linked.
    points = [m.start() for m in boundary.finditer(code)] + [len(code)]
    start = 0
    for i, end in enumerate(points):
        if start == end or (i + 1 < len(points) and points[i + 1] - start <= LARGE_FUNCTION):
            continue
        file = source / f"part{start}.c"
        file.write_bytes((b'#include "types.h"\n' if start else b"") + code[start:end])
        yield file
        start = end


def translate(args, source, cc, jobs):
    # Let wtime emit scalar temporaries even for the largest functions.
    # This keeps the Windows player small after Zig optimizes each unit.
    compact = not args.cli and args.platform == "windows" and not args.baseline
    options = ["--c-opt", "O2"] if compact or args.cli else []
    if args.cli:
        # The complete CLI includes the Component Model interpreter. Its
        # generated C can exceed the compiler launcher's 256 MiB budget.
        compiler = [args.compiler + ".elf", "--allow-files", "/", "--allow-env", "*",
                    "--output-limit", "4294967296", "--"]
    else:
        compiler = [args.compiler]
    module = args.out / ("pen.wasm" if args.cli else "player.wasm")
    subprocess.run([*compiler, module, "--backend", "c", *options, "-o", source], check=True)
    return compile_objects(source, args.out / ".objects", cc, jobs, args.baseline, compact=compact)


def compile_objects(source, objects, cc, jobs, baseline, *, compact=False):
    objects.mkdir(exist_ok=True)
    build = sha256(subprocess.check_output(["zig", "version"]) + repr(cc).encode())
    for header in sorted(source.glob("*.h")):
        build.update(header.name.encode() + b"\0" + header.read_bytes())

    def compile_unit(file, fast=baseline):
        if compact:
            flags = ["-Oz"]
        else:
            flags = ["-O0" if fast or file.stat().st_size > LARGE_FUNCTION else "-O1"]
        digest = build.copy()
        digest.update(repr(flags).encode() + file.read_bytes())
        obj = objects / (digest.hexdigest() + ".o")
        if not obj.exists():
            pending = file.with_suffix(".o")
            subprocess.run([*cc, *flags, "-w", "-c", file, "-o", pending], check=True)
            pending.replace(obj)
        return obj

    files = sorted(units(source), key=lambda f: -f.stat().st_size)
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        built = list(pool.map(compile_unit, files))
        if baseline and TARGETS["macos-arm64"] in cc:
            # AArch64 BL reaches 128 MiB. Zig can overflow a branch to
            # a stub at the far end of __text depending on object order.
            # Bound the text by the total object size, leaving room for
            # the platform host and stubs. Keep the giant bodies at -O0.
            eligible = [i for i, f in enumerate(files) if f.stat().st_size <= LARGE_FUNCTION]
            eligible.sort(key=lambda i: -built[i].stat().st_size)
            # Fixed batches keep the same objects regardless of job count.
            for start in range(0, len(eligible), 4):
                if sum(obj.stat().st_size for obj in built) <= 124 * 1024 * 1024:
                    break
                group = eligible[start:start+4]
                for i, obj in zip(group, pool.map(lambda i: compile_unit(files[i], False), group)):
                    built[i] = obj
        return built


def goose(args, src, dest, host=False):
    if args.check:
        subprocess.run([args.goosew, "--check", src], check=True)
        return
    flags = ["--shared", "--standalone"] if host else []
    subprocess.run([args.goosew, src, "--target", "c", "-O1", *flags, "-o", dest], check=True)


def link(args, root, cc, files, role, mark):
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
    # Ship the same decoder, validator and C emitter as the pinned
    # wtime-aot. Zig or the system compiler links the resulting library.
    path = root / "wtime"
    subprocess.run(["bash", PEN / "wtime.sh", args.goosew, "--stage-portable", path], check=True)
    src = path / "src" / "emit.goose"
    shutil.copy(PORT / "emit.goose", src)
    if args.check:
        subprocess.run([args.goosew, "--check", src], check=True)
        return
    c = root / "emit.c"
    subprocess.run([args.goosew, src, "--target", "c", "-O1", "--stack-reserve", "1G", "-o", c], check=True)
    windows = args.platform == "windows"
    name = "wtime-emit.exe" if windows else "wtime-emit"
    flags = ["-s", "-Wl,--stack,67108864"] if windows else ["-Wl,-stack_size,0x4000000"]
    subprocess.run([*cc, "-O1", c, *flags, "-o", root / name], check=True)
    (root / name).replace(args.out / name)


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
    objects = translate(args, root / "wasm", cc, jobs)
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
    parser.add_argument("--baseline", action="store_true")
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
