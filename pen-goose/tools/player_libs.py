"""Reproducible SDL and Opus dependencies for the native player devices."""
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import zipfile


def download(cache, url, checksum):
    cache.mkdir(parents=True, exist_ok=True)
    file = cache / url.rsplit("/", 1)[1]
    if not file.exists() or sha256(file.read_bytes()).hexdigest() != checksum:
        with tempfile.TemporaryDirectory(dir=cache) as tmp:
            pending = Path(tmp) / file.name
            subprocess.run(["curl", "--retry", "3", "-fsSL", url, "-o", pending], check=True)
            if sha256(pending.read_bytes()).hexdigest() != checksum:
                raise ValueError(f"{file.name} did not match its release digest")
            pending.replace(file)
    return file


def sdl_device(cache, out, windows):
    source = "https://github.com/libsdl-org/SDL/releases/download/release-2.32.10/"
    if windows:
        archive = download(cache, source + "SDL2-2.32.10-win32-x64.zip",
                           "6cf9706eefd0a4a06dc764007934d428afaf029fabdd408a9e646048c91e18fb")
        with zipfile.ZipFile(archive) as files:
            (out / "SDL2.dll").write_bytes(files.read("SDL2.dll"))
    else:
        archive = download(cache, source + "SDL2-2.32.10.dmg",
                           "4a7ac31640d70214e848f994be8a12849c0f97918a7e6c2e27a40036166d1a7f")
        binary = subprocess.check_output([shutil.which("7zz") or "7z", "e", "-so", archive, "SDL2/SDL2.framework/Versions/A/SDL2"])
        if sha256(binary).hexdigest() != "bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91":
            raise ValueError("unexpected universal SDL2 framework")
        (out / "SDL2").write_bytes(binary)
    license_file = download(cache, "https://raw.githubusercontent.com/libsdl-org/SDL/release-2.32.10/LICENSE.txt",
                            "97f35b302b361680ec1e891e95d2d52097bb95abff361434916d99dc1305f127")
    shutil.copyfile(license_file, out / "LICENSE.SDL2")


def xiph(cache, path, digest):
    archive = download(cache, f"https://downloads.xiph.org/releases/{path}.tar.gz", digest)
    directory = cache / path.split("/")[1]
    if not directory.exists():
        with tempfile.TemporaryDirectory(dir=cache) as tmp, tarfile.open(archive) as package:
            package.extractall(tmp, filter="data")
            (Path(tmp) / directory.name).rename(directory)
    return directory


def opus_device(cache, out, cc, jobs, windows):
    """Compile the upstream portable C sources into one local-file decoder."""
    opus = xiph(cache, "opus/opus-1.5.2", "65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1")
    ogg = xiph(cache, "ogg/libogg-1.3.5", "0eb4b4b9420a0f51db142ba3f9c64b333f826532dc0f48c6410ae51f4799b664")
    library = xiph(cache, "opus/opusfile-0.12", "118d8601c12dd6a44f52423e68ca9083cc9f2bfe72da7a8c1acb22a80ae3550b")
    with (out / "LICENSE.OPUS").open("wb") as licenses:
        for component in (opus, ogg, library):
            licenses.write(component.name.encode() + b"\n" + (component / "COPYING").read_bytes() + b"\n")
    filename = "libopusfile-0.dll" if windows else "libopusfile.dylib"
    version = subprocess.check_output(["zig", "version"])
    key = sha256(version + Path(__file__).read_bytes() + repr(cc).encode()).hexdigest()
    directory = cache / key
    directory.mkdir(exist_ok=True)
    binary = directory / filename
    if not binary.exists():
        includes = [opus, opus / "include", opus / "celt", opus / "silk", opus / "silk" / "float",
                    ogg / "include", library / "include"]
        flags = ["-DOPUS_BUILD", "-DVAR_ARRAYS", "-DHAVE_LRINTF", "-DHAVE_LRINT", "-O2"]
        sources = [ogg / "src" / name for name in ("bitwise.c", "framing.c")]
        sources += [library / "src" / name for name in ("internal.c", "info.c", "opusfile.c", "stream.c")]
        for module in ("opus", "silk", "celt"):
            makefile = (opus / f"{module}_sources.mk").read_text().replace("\\\n", " ")
            for line in makefile.splitlines():
                if re.match(r"^\w+_SOURCES(_FLOAT)?\s*=", line):
                    sources.extend(opus / f for f in line.split("=", 1)[1].split())

        def compile_file(path):
            obj = directory / (str(path.relative_to(cache)).replace("/", "-") + ".o")
            subprocess.run([*cc, "-w", "-c", *flags, *["-I" + str(i) for i in includes], path, "-o", obj], check=True)
            return obj

        with ThreadPoolExecutor(max_workers=jobs) as pool:
            objects = list(pool.map(compile_file, sources))
        if windows:
            symbols = directory / "opusfile.def"
            symbols.write_text("EXPORTS\nop_open_memory\nop_pcm_total\nop_link_count\nop_channel_count\n"
                               "op_pcm_seek\nop_read_float_stereo\nop_free\n")
            objects.append(symbols)
        subprocess.run([*cc, "-shared", "-s", *objects, "-o", binary], check=True)
    shutil.copyfile(binary, out / filename)
