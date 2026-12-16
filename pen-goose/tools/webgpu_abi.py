"""Generate Goose FFI records for the pinned 64-bit WebGPU C ABI.

The GPU build runs this in its private source directory. Use the actual
declarations for field order and widths. Goose records are packed so add
the ABI alignment bytes explicitly, including the end of array elements.
"""
from pathlib import Path
import os
import re
import subprocess
import sys


def generate(header, sources):
    text = subprocess.check_output(
        [os.environ.get("CC", "cc"), "-xc", "-E", "-P", header], text=True)
    records = dict(re.findall(r"typedef struct (WGPU\w+)\s*\{([^}]*)\}", text))
    enums = set(re.findall(r"typedef enum (WGPU\w+)\s*\{", text))
    numbers = dict(re.findall(r"\b(WGPU\w+_\w+)\s*=\s*(0x[\da-fA-F]+|\d+)", text))
    widths = {
        "WGPUBool": "u32", "uint32_t": "u32", "uint64_t": "u64",
        "uint16_t": "u16", "int32_t": "i32", "size_t": "u64",
        "float": "f32", "double": "f64",
    }
    words = set(re.findall(r"\bWGPU\w+", sources))
    layout = {}
    out = [
        "// Generated from webgpu.h by tools/webgpu_abi.py for this build.",
        "// Copyright 2019-2023 WebGPU-Native developers. SPDX-License-Identifier: BSD-3-Clause",
    ]
    for name in sorted(words & numbers.keys()):
        out.append(f"const {name}: u32 = {int(numbers[name], 0)};")

    def record(name):
        if name in layout:
            return layout[name]
        fields = []
        size, align = 0, 1

        def pad(n):
            nonlocal size
            # Explicit scalars work even in callback info passed by value.
            while n:
                width = 4 if n >= 4 else 2 if n >= 2 else 1
                fields.append(f"    reserved{size}: u{width*8} = 0,")
                n -= width
                size += width

        for item in records[name].split(";"):
            if not item.strip():
                continue
            ctype, key = item.strip().rsplit(None, 1)
            if key in {"type", "module", "ref", "override"}:
                key += "_"
            if "*" in ctype:
                typ = "u64"
            elif ctype in records:
                typ = ctype
            elif ctype in enums:
                typ = "u32"
            elif ctype in widths:
                typ = widths[ctype]
            else:
                # The remaining types are opaque handles, flags and callbacks.
                assert ctype.startswith("WGPU"), ctype
                typ = "u64"
            if typ in records:
                length, alignment = record(typ)
                default = f"{typ} {{}}"
            else:
                length = alignment = int(typ[1:]) // 8
                default = "0.0" if typ.startswith("f") else "0"
            align = max(align, alignment)
            pad(-size % alignment)
            fields.append(f"    {key}: {typ} = {default},")
            size += length
        pad(-size % align)
        layout[name] = size, align
        out.extend([f"\nstruct {name} {{", *fields, "}"])
        return size, align

    for name in sorted(words & records.keys()):
        record(name)
    out.append("")
    # Goose passes a fixed record by address at the native ABI. A zero-byte
    # memmove returns that address and permits identical source and destination.
    # This avoids re-entering the callback library from compiler threads.
    for typ in sorted(layout.keys() | {"u8", "u32", "u64"}):
        out.append(f'extern fn gpu_pointer(dst: const {typ}&, src: const {typ}&, n: u64) -> u64 = "memmove";')
        out.append(f'fn gpu_address(value: const {typ}&) -> u64 {{ return gpu_pointer(value,value,0); }}')
    return "\n".join(out) + "\n"


if __name__ == "__main__":
    header = Path(sys.argv[1])
    sources = "\n".join(Path(file).read_text() for file in sys.argv[2:])
    print(generate(header, sources), end="")
