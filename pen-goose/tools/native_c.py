"""Translate a native Goose device to C for the system compiler.

Goose opens every library named by a reachable extern block at startup and
stops when one is missing. Pen's devices name optional libraries, such as
Steam and the wgpu extensions, and open ./guest.so from the directory where
the guest was just compiled. Resolve each symbol at its first call instead.

A shared library without Goose threads also keeps one native stack limit for
the process. wgpu calls our library from its own threads, so keep the limit
per thread.

Usage: native_c.py GOOSEW SOURCE OUTPUT [compiler flags]
"""
from pathlib import Path
import re
import subprocess
import sys

BIND = '''
#ifdef _WIN32
#include <windows.h>
#else
#include <dlfcn.h>
#endif
static GS_NORETURN void pen_missing(const char *name) {
    char message[512];
    snprintf(message, sizeof message, "cannot load %s", name);
    gs_panic(message);
}
static void *pen_external(void **slot, const char *library, const char *name) {
    if (*slot) return *slot;
#ifdef _WIN32
    HMODULE handle = LoadLibraryA(library);
    if (!handle) pen_missing(library);
    void *symbol = (void *)GetProcAddress(handle, name);
#else
    void *handle = dlopen(library, RTLD_NOW | RTLD_LOCAL);
    if (!handle) pen_missing(dlerror());
    void *symbol = dlsym(handle, name);
#endif
    if (!symbol) pen_missing(name);
    *slot = symbol;
    return symbol;
}
'''
TABLES = re.compile(
    r'(?:extern void \*g_dlsym_\d+;\n)+static const gs_dllib libraries\[\]=\{\n(.*?)\};\n'
    r'static const gs_dlbind bindings\[\]=\{\n(.*?)\};\ngs_dl_bind\(libraries,\d+,bindings,(\d+)\);\n', re.S)
SLOT = re.compile(r'(?m)^G_FN void \*g_dlsym_\d+;$')


def bind_late(code):
    tables = TABLES.search(code)
    if not tables:
        return code
    libraries = re.findall(r'^\{("[^\n]*"),NULL,NULL,NULL\},$', tables[1], re.M)
    symbols = {slot: (libraries[int(library)], name) for library, name, slot in
               re.findall(r'^\{(\d+),("[^\n]*"),&g_dlsym_(\d+)\},$', tables[2], re.M)}
    if len(symbols) != int(tables[3]):
        raise ValueError("unexpected goosew library table")
    code = code[:tables.start()] + code[tables.end():]
    first = SLOT.search(code).start()
    code = code[:first] + BIND.lstrip() + code[first:]
    calls = 0

    def call(match):
        nonlocal calls
        calls += 1
        library, name = symbols[match[1]]
        return f")pen_external(&g_dlsym_{match[1]},{library},{name}))("

    code = re.sub(r"\)g_dlsym_(\d+)\)\(", call, code)
    # Each slot is now named by its definition and by calls through it.
    if len(re.findall(r"\bg_dlsym_\d+", code)) != calls + len(symbols):
        raise ValueError("unexpected use of a goosew library slot")
    return code


def stack_limits(code):
    code, count = re.subn(r"(?m)^(G_SHARED) GS_TLS (uintptr_t g_native_stack_(?:low|guard)\b)",
                          r"\1 PEN_TLS \2", code)
    if count == 0:
        return code
    define = "#ifdef _MSC_VER\n#define PEN_TLS __declspec(thread)\n#else\n#define PEN_TLS __thread\n#endif\n"
    return define + code


def translate(goosew, source, output, flags=()):
    subprocess.run([goosew, source, "--target", "c", *flags, "-o", output], check=True)
    path = Path(output)
    path.write_text(stack_limits(bind_late(path.read_text())))


if __name__ == "__main__":
    translate(*sys.argv[1:4], sys.argv[4:])
