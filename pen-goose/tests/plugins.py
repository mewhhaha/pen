"""Exercise the language plugin boundary independently of the bundled plugin."""
import gzip
import json
import os
from pathlib import Path
import re
import shutil
import signal
import struct
import subprocess
import tarfile
import tempfile
import time

from packing import check_publication
from publish import check_stores


def standard32(wat):
    """Use the WIT Standard32 name mangling on a test reactor."""
    def export(match):
        post, interface, method = match.groups()
        return f'"cm32p2|pen:plugin/{interface}@0.4|{method}{"_post" if post else ""}"'

    wat = re.sub(r'"(cabi_post_)?pen:plugin/([a-z]+)@0\.4\.0#([^"]+)"', export, wat)
    wat = re.sub(r'"pen:plugin/([a-z]+)@0\.4\.0"', r'"cm32p2|pen:plugin/\1@0.4"', wat)
    return (wat.replace('"memory"', '"cm32p2_memory"')
            .replace('"cabi_realloc"', '"cm32p2_realloc"')
            .replace('"[resource-drop]child"', '"child_drop"'))


def read_leb(binary, at):
    value = shift = 0
    while True:
        byte = binary[at]
        at += 1
        value |= (byte & 127) << shift
        if byte < 128:
            return value, at
        shift += 7


def adapter_first(component):
    """Exchange Squid's reactor and shim, preserving core instance references."""
    binary = Path(component).read_bytes()

    sections, modules = [], []
    at = 8
    while at < len(binary):
        kind = binary[at]
        size, start = read_leb(binary, at + 1)
        end = start + size
        section = bytearray(binary[at:end])
        if kind == 1:
            modules.append(len(sections))
        if kind == 2:
            count, pos = read_leb(binary, start)
            for _ in range(count):
                instantiate = binary[pos] == 0
                pos += 1
                if instantiate:
                    index, after = read_leb(binary, pos)
                    if index < 2:
                        assert after == pos + 1
                        section[pos - at] = 1 - index
                    pos = after
                args, pos = read_leb(binary, pos)
                for _ in range(args):
                    length, pos = read_leb(binary, pos)
                    _, pos = read_leb(binary, pos + length + 1)
            assert pos == end
        sections.append(section)
        at = end
    first, second = modules[:2]
    sections[first], sections[second] = sections[second], sections[first]
    return binary[:8] + b"".join(sections)


def leb(n):
    return bytes([n]) if n < 128 else bytes([(n & 127) | 128]) + leb(n >> 7)


def section(tag, data):
    return bytes([tag]) + leb(len(data)) + data


def method_group(owner, first_type, method, source, exposed):
    aliases = bytearray([3])
    members = bytearray([1, 1, 3])
    for kind, name, index in [(3, "generated-file", first_type), (3, "generation", first_type + 1), (1, source, method)]:
        aliases += bytes([kind, 0, owner]) + leb(len(name)) + name.encode()
        label = exposed if kind == 1 else name
        members += b"\0" + leb(len(label)) + label.encode() + bytes([kind, index])
    return section(6, aliases) + section(5, members)


def composed_clock(child, core, host=False):
    """Lower a sibling component's clock into the code generator."""
    def string(name):
        return leb(len(name)) + name.encode()
    header = child[:8]
    label = string("resolution")
    interface = string("wasi:clocks/monotonic-clock@0.2.0")
    # Optionally feed the provider a real host clock. Its own resolution
    # export must still win when the consumer asks for the same interface.
    prefix = header
    if host:
        for tag, start, end in core_sections(child):
            if tag not in (7, 10):
                break
            prefix += section(tag, child[start:end])
    clock = prefix + section(1, core)
    if host:
        clock += (section(6, bytes([1, 1, 0, 0]) + label)
                  + section(8, bytes([1, 1, 0, 0, 0]))
                  + section(2, bytes([2, 1, 1]) + string("tick") + bytes([0, 0, 0, 0, 1])
                            + string("host") + bytes([0x12, 0])))
    else:
        clock += section(2, bytes([1, 0, 0, 0]))
    i = int(host)
    clock += (section(6, bytes([1, 0, 0, 1, i]) + string("query"))
              + section(7, bytes([1, 0x40, 0, 0, 0x77]))
              + section(8, bytes([1, 0, 0, i, 0, i]))
              + section(11, bytes([1, 0]) + label + bytes([1, i, 0])))
    return clock_pair(prefix, clock, child, interface if host else b"")


def clock_pair(prefix, clock, child, host):
    i = int(bool(host))
    interface = b"\x21wasi:clocks/monotonic-clock@0.2.0"
    codegen = b"\x18pen:plugin/codegen@0.4.0"
    argument = host + bytes([5, 0]) if host else b""
    return (prefix + section(4, clock) + section(4, child)
            + section(5, bytes([2, 0, 0, i]) + argument + bytes([0, 1, 1]) + interface + bytes([5, i]))
            + section(6, bytes([1, 5, 0, i+1]) + codegen)
            + section(11, bytes([1, 0]) + codegen + bytes([5, i+2, 0])))


def composed_stage(child, provider, allocator):
    """Pass the guest interface to a stateful provider with its own allocator."""
    def string(s):
        return leb(len(s)) + s.encode()
    guest = string("pen:plugin/guest@0.4.0")
    run = string("run-u32-packet")
    # trap-info, call-error and run-u32-packet from pen-plugin.wit.
    interface = (b"\x01\x42\x0b\x01\x72\x05" + string("kind") + b"\x73" + string("message") + b"\x73"
                 + b"".join(string(k) + b"\x79" for k in ("unit", "start", "end"))
                 + b"\x04\0" + string("trap-info") + b"\x03\0\0"
                 + b"\x01\x6b\x01\x01\x6f\x02\x73\x02\x01\x71\x03"
                 + string("invalid") + b"\x01\x73\0" + string("trapped") + b"\x01\x03\0"
                 + string("timeout") + b"\0\0\x04\0" + string("call-error") + b"\x03\0\x04"
                 + b"\x01\x70\x7d\x01\x70\x79\x01\x6a\x01\x07\x01\x05\x01\x40\x03"
                 + string("wasm") + b"\x06" + string("export-name") + b"\x73" + string("input")
                 + b"\x07\0\x08\x04\0" + run + b"\x01\x09")
    return composed_import(child, provider, allocator, guest, run, interface)


def composed_import(child, provider, allocator, guest, run, interface):
    def string(s):
        return leb(len(s)) + s.encode()
    prefix = child[:8] + section(7, interface) + section(10, b"\x01\0" + guest + b"\x05\0")
    # Lower the host call into the allocator's memory and pass both to
    # the provider, which checks the result before advancing its clock.
    clock = (prefix + section(1, allocator) + section(1, provider)
             + section(2, bytes([1, 0, 0, 0]))
             + section(6, bytes([3, 0, 2, 1, 0]) + string("memory")
                       + bytes([0, 0, 1, 0]) + string("cabi_realloc") + bytes([1, 0, 0]) + run)
             + section(8, bytes([1, 1, 0, 0, 2, 3, 0, 4, 0]))
             + section(2, bytes([2, 1, 2]) + run + bytes([0, 1]) + string("memory")
                       + bytes([2, 0, 0, 1, 1]) + guest + bytes([0x12, 1]))
             + section(6, bytes([1, 0, 0, 1, 2]) + string("query"))
             + section(7, bytes([1, 0x40, 0, 0, 0x77]))
             + section(8, bytes([1, 0, 0, 2, 0, 1]))
             + section(11, bytes([1, 0]) + string("resolution") + bytes([1, 1, 0])))
    return clock_pair(prefix, clock, child, guest)


def lifted_codegen(core, other_memory=False, module="system", field="query", encoding=0, forwarding=None, regroup=False, providers=(), alias_query=False, project=False, shared=None, list_provider=None):
    """Exercise canonical ABI bindings without requiring a component assembler."""
    def string(name):
        return leb(len(name)) + name.encode()

    def alias(kind, owner, name):
        return bytes([0, kind, 1, owner]) + string(name)

    def export(name, kind, index):
        return b"\0" + string(name) + bytes([kind, index])

    # Lower the public clock resolution to a private system.query function
    # in core instance 0. Both reactors receive that instance as an argument.
    clock = b"\x01\x42\x02\x01\x40\0\0\x77\x04" + export("resolution", 1, 0)
    imports = b"\x01" + export("wasi:clocks/monotonic-clock@0.2.0", 5, 0)
    method = b"\x01\x01\0\0" + string("resolution")
    lower = bytes([1, 1, 0, 0, 0])
    bindings = b"\x01\x01\x01" + string(field) + b"\0\0"
    instance = b"\0\0\x01" + string(module) + bytes([0x12, int(forwarding is not None)])

    # The result and function types from wit/pen-plugin.wit.
    file = b"\x72\x02" + string("path") + b"\x73" + string("contents") + b"\x73"
    lists = b"\x70\x01\x70\x73"
    generation = b"\x72\x02" + string("files") + b"\x02" + string("remove") + b"\x03"
    result = b"\x6a\x01\x04\x01\x73"
    generate = b"\x40\x03" + b"".join(string(s) + b"\x73" for s in ("schema-json", "extensions-json", "settings"))
    types = b"\x06" + file + lists + generation + result + generate + b"\0\x05"

    aliases = b"\x04" + alias(2, 1 if other_memory else 2, "arena")
    aliases += b"".join(alias(0, 2, key) for key in ("reserve", "release", "build"))
    # Lift core function 3 with memory 0, realloc 1, post-return 2 and type 6.
    lift = bytes([1, 0, 0, 3, 4, encoding, 3, 0, 4, 1, 5, 2, 6])
    api = bytes([1, 1, 3]) + export("generated-file", 3, 1) + export("generation", 3, 4) + export("generate", 1, 1)
    if shared is not None:
        # The same memory is visible through two aliases. Pick the memory
        # and allocator independently of the module exporting the method.
        owner, alloc, projected, with_clock = shared
        reactor = section(7, clock) + section(10, imports) + section(6, method)
        reactor += section(1, providers[0]) + section(2, bytes([1, 0, 0, 0]))
        if projected:
            fields = [(0, "query"), (1, "calls"), (2, "arena"), (3, "next")]
            reactor += section(6, bytes([len(fields)]) + b"".join(alias(k, 0, n) for k,n in fields))
            reactor += section(2, bytes([1, 1, len(fields)]) +
                               b"".join(string("via-" + n) + bytes([k, 0]) for k,n in fields))
        arg = int(projected)
        main = arg + 1
        args = string(module) + bytes([0x12, arg])
        if with_clock:
            reactor += section(8, lower) + section(2, bindings[:-1] + bytes([arg]))
            args += string("timer") + bytes([0x12, main])
            main += 1
        reactor += section(1, core) + section(2, bytes([1, 0, 1, 1 + with_clock]) + args)
        memory = alias(2, main, "arena") if owner else alias(2, arg, "via-arena" if projected else "arena")
        reactor += section(6, bytes([4]) + memory
                           + alias(0, main if alloc else 0, "reserve")
                           + alias(0, main, "release") + alias(0, main, "build"))
        first = arg + with_clock
        lift = bytes([1, 0, 0, first+2, 4, encoding, 3, arg, 4, first, 5, first+1, 6])
    elif providers:
        # Pass each helper either the previous instance or a new instance
        # exposing only its "next" function under the name "query".
        reactor = section(7, clock) + section(10, imports) + section(6, method)
        source = -1
        funcs = 0
        for i, provider in enumerate(providers):
            if i and project:
                reactor += section(6, b"\x01" + alias(0, source, "next"))
                reactor += section(2, bindings[:-1] + bytes([funcs]))
                source += 1
                funcs += 1
            args = b"\0" if i == 0 else b"\x01" + string(module) + bytes([0x12, source])
            reactor += section(1, provider) + section(2, bytes([1, 0, i]) + args)
            source += 1
        if alias_query:
            reactor += section(6, b"\x01" + alias(0, source, "next"))
            reactor += section(2, bindings[:-1] + bytes([funcs]))
            source += 1
            funcs += 1
        if not funcs:
            reactor += section(8, lower)
            funcs = 1
        lift = bytes([1, 0, 0, funcs+2, 4, encoding, 3, 0, 4, funcs, 5, funcs+1, 6])
        instance = bytes([1, 0, len(providers), 1]) + string(module) + bytes([0x12, source])
        reactor += section(1, core) + section(2, instance)
        aliases = b"\x04" + alias(2, source + 1, "arena")
        aliases += b"".join(alias(0, source + 1, key) for key in ("reserve", "release", "build"))
        reactor += section(6, aliases)
    elif forwarding is None and list_provider is None:
        reactor = (section(7, clock) + section(10, imports) + section(6, method)
                   + section(8, lower) + section(2, bindings) + section(1, core)
                   + section(2, b"\x02" + instance * 2) + section(6, aliases))
    else:
        key = "get-random-bytes"
        random = b"\x01\x42\x03\x01\x70\x7d\x01\x40\x01" + string("len") + b"\x77\0\0\x04" + export(key, 1, 1)
        imports = b"\x01" + export("wasi:random/random@0.2.0", 5, 0)
        if list_provider is not None:
            # The allocator for an imported list belongs to the provider.
            # The exported method uses the imported memory and its own allocator.
            aliases = b"\x03" + alias(2, 0, "arena") + b"\x01\0\0" + string(key) + alias(0, 0, "reserve-list")
            lower = bytes([1, 1, 0, 0, 2, 3, 0, 4, 0])
            methods = b"\x03" + b"".join(alias(0, 2, key) for key in ("build", "reserve", "release"))
            args = bytes([1, 0, 1, 2]) + string("arena") + b"\x12\0" + string(module) + b"\x12\x01"
            reactor = (section(7, random) + section(10, imports) + section(1, list_provider)
                       + section(2, b"\x01\0\0\0") + section(6, aliases) + section(8, lower)
                       + section(2, bindings[:-1] + b"\x01") + section(1, core) + section(2, args)
                       + section(6, methods))
            lift = bytes([1, 0, 0, 2, 4, encoding, 3, 0, 4, 3, 5, 4, 6])
        else:
            # Instantiate with a forwarding table, then fill it with the lower.
            shim, fixup = forwarding
            aliases = b"\x03" + alias(2, 2, "arena") + b"\x01\0\0" + string(key) + alias(0, 2, "reserve-list")
            lower = bytes([1, 1, 0, 0, 2, 3, 0, 4, 1])
            actual = b"\x02\x01\x01" + string("0") + b"\0\x02\0\x02\x03"
            actual += string("main") + b"\x12\x02"
            actual += string("actual") + b"\x12\x03" + string("shim") + b"\x12\0"
            methods = b"\x03" + b"".join(alias(0, 2, key) for key in ("build", "reserve", "release"))
            reactor = (section(7, random) + section(10, imports) + section(1, core) + section(1, shim)
                       + section(2, b"\x01\0\x01\0") + section(6, b"\x01" + alias(0, 0, "0"))
                       + section(2, b"\x02" + bindings[1:] + instance)
                       + section(1, fixup) + section(6, aliases) + section(8, lower)
                       + section(2, actual) + section(6, methods))
            # Core function 3, memory 0, realloc 4, post-return 5.
            lift = bytes([1, 0, 0, 3, 4, encoding, 3, 0, 4, 4, 5, 5, 6])
    component = b"\0asm\x0d\0\x01\0" + reactor + section(7, types) + section(8, lift) + section(5, api)
    if regroup:
        component += method_group(1, 7, 2, "generate", "generate")
    instance_id = 2 if regroup else 1
    return component + section(11, b"\x01" + export("pen:plugin/codegen@0.4.0", 5, instance_id) + b"\0")


def wide_codegen(source, encoding, malformed=False):
    # Latin-1 extensions, non-BMP settings. Check the tag before echoing
    # the arguments so matching mistakes on both sides cannot cancel out.
    if encoding == 2:
        source = source.replace("i32.const 40 local.get 0", """
          local.get 3 i32.const 0 i32.lt_s if unreachable end
          local.get 5 i32.const 0 i32.ge_s if unreachable end
          i32.const 40 local.get 0""")
    # A host may grow or shrink a provisional string allocation in place.
    # This fixture has only one allocation in progress at a time.
    source = source.replace("    global.get $next\n    global.get $next local.get 3 i32.add global.set $next",
                            """    local.get 0 if
      local.get 0 local.get 3 i32.add i32.const 1 i32.add i32.const -2 i32.and global.set $next
      local.get 0 return
    end
    global.get $next
    global.get $next local.get 3 i32.add i32.const 1 i32.add i32.const -2 i32.and global.set $next""")
    for i, name in enumerate(("gen/schema", "gen/extensions", "gen/settings", "gen/old")):
        old = 128 + 16*i
        new = 256 + 32*i
        raw = name.encode("utf-16le" if encoding == 1 else "latin-1")
        if malformed and not i:
            raw = b"\x00\xd8" + raw[2:]
        data = "".join(f"\\{b:02x}" for b in raw)
        source = source.replace(f'(i32.const {old}) "{name}"', f'(i32.const {new}) "{data}"')
        source = source.replace(f"\\{old:02x}\\00\\00\\00", f"\\{new%256:02x}\\01\\00\\00")
    return source


def forwarding_component(binary, decoy=None, tests=None, sibling=False):
    """Wrap a complete component and pass its imported instances through by name."""
    pos = 8
    out = binary[:8]
    imports = []
    while pos < len(binary):
        start = pos
        tag = binary[pos]
        pos += 1
        if tag in (1, 4):
            break
        size, pos = read_leb(binary, pos)
        if tag == 7:
            interface = binary[pos:pos+size]
        if tag == 10:
            assert binary[pos:pos+2] == b"\x01\x00"
            length, first = read_leb(binary, pos+2)
            if binary[first:first+length].startswith(b"wasi:cli/environment@"):
                env_type, env_index = interface, len(imports)
            imports.append(binary[pos+2:first+length])
        pos += size
        out += binary[start:pos]
    sources = list(range(len(imports)))
    if sibling:
        # Route the environment through a sibling. This requires a
        # component instance as an argument to the language plugin.
        assert tests is None and decoy is None
        name = imports[env_index]
        provider = (binary[:8] + section(7, env_type) + section(10, b"\x01\x00" + name + b"\x05\x00")
                    + section(11, b"\x01\x00" + name + b"\x05\x00\x00"))
        out += section(4, provider)
        out += section(5, bytes([1, 0, 0, 1]) + name + bytes([5, env_index]))
        out += section(6, bytes([1, 5, 0, len(imports)]) + name)
        sources[env_index] = len(imports) + 1
    if decoy is not None:
        out += section(4, decoy)
    out += section(4, binary)
    args = b"".join(name + bytes([5, i]) for i, name in zip(sources, imports))
    out += section(5, bytes([1, 0, int(sibling or decoy is not None), len(imports)]) + args)
    primary = first = len(imports) + 2 * int(sibling)
    if tests is not None:
        # A second instance supplies discovery only, with private memory
        # and a deliberately unusable compiler session destructor.
        out += section(4, tests)
        out += section(5, bytes([1, 0, 1 + int(decoy is not None), len(imports)]) + args)
        first += 1
    for i, interface in enumerate(("compiler", "tests", "codegen")):
        name = f"pen:plugin/{interface}@0.4.0".encode()
        label = leb(len(name)) + name
        instance = first if interface == "tests" else primary
        out += section(6, bytes([1, 5, 0, instance]) + label)
        out += section(11, bytes([1, 0]) + label + bytes([5, first+1+2*i, 0]))
    return out


def private_wrapper(binary):
    """Use private interface names on both sides of the nested instance."""
    out = bytearray(forwarding_component(binary))
    for kind, start, end in core_sections(out):
        if kind == 4:
            child = out[start:end]
            for tag, a, b in core_sections(child):
                if tag in (10, 11):
                    child[a:b] = child[a:b].replace(b"pen:plugin/", b"lab:engine/")
            out[start:end] = child
        elif kind in (5, 6):
            out[start:end] = out[start:end].replace(b"pen:plugin/", b"lab:engine/")
    # An uninstantiated core definition has no effect on the selection.
    return out[:8] + section(1, b"\0asm\1\0\0\0") + out[8:]


def regroup_codegen(component, source, exposed):
    """Expose one method of lifted_codegen through an inline component instance."""
    def string(name):
        return leb(len(name)) + name.encode()

    # Each wrapper imports just the clock and forwards it to the inner
    # component. Share the public record types with the aliased function.
    prefix = component[:8]
    for tag, start, end in core_sections(component):
        if tag not in (7, 10):
            break
        prefix += section(tag, component[start:end])
    prefix += section(4, component)
    args = string("wasi:clocks/monotonic-clock@0.2.0") + bytes([5, 0])
    prefix += section(5, bytes([1, 0, 0, 1]) + args)
    api = string("pen:plugin/codegen@0.4.0")
    prefix += section(6, bytes([1, 5, 0, 1]) + api)
    return (prefix + method_group(2, 1, 0, source, exposed)
            + section(11, b"\x01\0" + api + bytes([5, 3, 0])))


def project_clock(component, source, exposed, target):
    """Regroup a host method under a private name before passing it to a child."""
    def string(name):
        return leb(len(name)) + name.encode()

    prefix = component[:8]
    for tag, start, end in core_sections(component):
        if tag not in (7, 10):
            break
        prefix += section(tag, component[start:end])
    clock = string("wasi:clocks/monotonic-clock@0.2.0")
    api = string("pen:plugin/codegen@0.4.0")
    # Keep the exported interface and all inner code unchanged. Only rename
    # the child's imported function in its type and first function alias.
    child = component.replace(string(source), string(exposed), 2)
    assert len(child) == len(component)
    return (prefix + section(4, child)
            + section(6, bytes([1, 1, 0, 0]) + string(source))
            + section(5, bytes([1, 1, 1, 0]) + string(target) + bytes([1, 0]))
            + section(5, bytes([1, 0, 0, 1]) + clock + bytes([5, 1]))
            + section(6, bytes([1, 5, 0, 2]) + api)
            + section(11, bytes([1, 0]) + api + bytes([5, 3, 0])))


def compile_core(source):
    # WABT 1.0.34 accepts stdin but requires a named output file.
    with tempfile.TemporaryDirectory() as work:
        module = Path(work) / "core.wasm"
        subprocess.run(["wat2wasm", "-", "-o", module], input=source, text=True, check=True)
        return module.read_bytes()


def environment_generators(wat, consumer):
    """The provider must see an empty WASI environment, even under the launcher."""
    def string(s):
        return leb(len(s)) + s.encode()

    ns = "wasi:cli/environment@0.2.0"
    for method, result, check in [
        ("get-environment", b"\x01\x6f\x02ss\x01\x70\0", 324),
        ("get-arguments", b"\x01\x70s", 324),
        ("initial-cwd", b"\x01\x6bs", 320),
    ]:
        n = 2 if method == "get-environment" else 1
        interface = (bytes([1, 0x42, n+2]) + result + bytes([1, 0x40, 0, 0, n-1, 4, 0])
                     + string(method) + bytes([1, n]))
        provider = f"""(module
          (import "{ns}" "{method}" (func $get (param i32)))
          (import "{ns}" "memory" (memory 8))
          (global $n (mut i64) (i64.const 40))
          (func (export "query") (result i64)
            i32.const {check} i32.const -1 i32.store
            i32.const 320 call $get
            i32.const {check} {"i32.load8_u" if check == 320 else "i32.load"} if unreachable end
            global.get $n i64.const 1 i64.add global.set $n global.get $n))"""
        yield composed_import(lifted_codegen(consumer), compile_core(provider), compile_core(wat),
                              string(ns), string(method), interface)


def process_generators(wat, consumer):
    """Use the compiler fixture's echo protocol from a generator, then a sibling."""
    def string(s):
        return leb(len(s)) + s.encode()

    ns = "pen:plugin/process@0.4.0"
    worker = Path(__file__).with_name("compiler.wat").read_text()
    imports = worker[worker.index('  (import "' + ns):worker.index('  (memory')]
    echo = worker[worker.index("  ;; Exercise the process transport"):worker.index('  (data (i32.const 480)')]
    echo = echo.replace("i32.const 2 i32.const 660 i32.load i32.const 664 i32.load call $log", "")
    imports += f'  (import "{ns}" "cache-directory" (func $cache (param i32)))\n'
    check = '''i32.const 800 call $cache
       i32.const 804 i32.load i32.eqz if unreachable end
       call $denied
       i32.const 255 call $echo i32.const 255 call $check_echo'''
    bare = wat.replace("(module", "(module\n" + imports + echo)
    bare = bare.replace("i32.const 40 local.get", check + "\n    i32.const 40 local.get")
    provider = f'''(module {imports} (import "{ns}" "memory" (memory 8))
        {echo}
        (global $n (mut i64) (i64.const 40))
        (func (export "query") (result i64)
          {check}
          global.get $n i64.const 1 i64.add global.set $n global.get $n))'''
    # Single imported resource and the child methods of pen:plugin/process.
    # The canonical resource.drop is a core function, not an interface export.
    def method(name, params, result, index):
        args = b"".join(string(label) + bytes([ty]) for label, ty in params)
        returns = bytes([0, result]) if result else b"\x01\0"
        return (b"\x01\x40" + leb(len(params)) + args + returns
                + b"\x04\0" + string(name) + bytes([1, index]))

    names = ["[method]child." + name for name in ("error-tail", "write", "read", "close-input", "wait")]
    names += ["spawn", "cache-directory"]
    own = [("self", 3)]
    interface = (b"\x01\x42\x1c\x04\0" + string("child") + b"\x03\x01\x01\x71\x03"
                 + string("closed") + b"\0\0" + string("timeout") + b"\0\0" + string("other") + b"\x01\x73\0"
                 + b"\x04\0" + string("read-error") + b"\x03\0\x01\x01\x68\0\x01\x70\x7d\x01\x6a\0\x01\x73"
                 + method(names[1], own + [("bytes", 4)], 5, 6)
                 + method(names[3], own, None, 7) + b"\x01\x6b\x79\x01\x6a\x01\x04\x01\x02"
                 + method(names[2], own + [("max", 0x79), ("timeout-ms", 8)], 9, 10)
                 + method(names[0], own, 0x73, 11) + b"\x01\x6b\x7a"
                 + method(names[4], own + [("timeout-ms", 8)], 12, 13)
                 + b"\x01\x70\x73\x01\x6f\x02\x73\x73\x01\x70\x0f\x01\x69\0\x01\x6a\x01\x11\x01\x73"
                 + method("spawn", [("name", 0x73), ("args", 14), ("env", 16)], 18, 19)
                 + method("cache-directory", [], 0x73, 20))
    child = lifted_codegen(consumer)
    prefix = child[:8] + section(7, interface) + section(10, b"\x01\0" + string(ns) + b"\x05\0")
    aliases = b"".join(b"\x01\0\0" + string(name) for name in names)
    lowers = b"".join(bytes([1, 0, i, 2, 3, 0, 4, 0]) for i in range(len(names)))
    funcs = b"".join(string(name) + bytes([0, i+1]) for i, name in enumerate(names + ["[resource-drop]child"]))
    clock = (prefix + section(1, compile_core(wat)) + section(1, compile_core(provider))
             + section(2, bytes([1, 0, 0, 0]))
             + section(6, bytes([10, 0, 2, 1, 0]) + string("memory")
                       + bytes([0, 0, 1, 0]) + string("cabi_realloc") + b"\x03\0\0" + string("child") + aliases)
             + section(8, b"\x08" + lowers + b"\x03\x01")
             + section(2, bytes([2, 1, 9]) + funcs + string("memory") + bytes([2, 0, 0, 1, 1]) + string(ns) + b"\x12\x01")
             + section(6, bytes([1, 0, 0, 1, 2]) + string("query"))
             + section(7, bytes([1, 0x40, 0, 0, 0x77]))
             + section(8, bytes([1, 0, 0, 9, 0, 2]))
             + section(11, bytes([1, 0]) + string("resolution") + bytes([1, 7, 0])))
    return compile_core(bare), clock_pair(prefix, clock, child, string(ns))


def file_generators(root, consumer, wat, shared=None):
    """Call files through both the bare reactor and an independent component."""
    def string(s):
        return leb(len(s)) + s.encode()

    allocator = compile_core(wat)
    files = "pen:plugin/files@0.4.0"
    # The result discriminant is at 320. Check both the payload length
    # and its first word, including names sorted by the host.
    checks = [("read", root / "pen.json"), ("canonical", root / "gen"),
              ("read-directory", root / "gen"), ("is-file", root / "pen.json"),
              ("exists", root / "gen"), ("read", root / "missing")]
    if shared:
        checks.append(("read", shared))
    for method, path in checks:
        name = os.fsencode(path.resolve())
        flag = method in ("exists", "is-file")
        label = "directory" if method == "read-directory" else "path"
        types = []
        result = b"\x7f"
        if not flag:
            payload = b"\x73"
            if method != "canonical":
                types.append(b"\x01\x70" + (b"\x7d" if method == "read" else b"\x73"))
                payload = b"\0"
            result = leb(len(types))
            types.append(b"\x01\x6a\x01" + payload + b"\x01\x73")
        signature = b"\x01\x40\x01" + string(label) + b"\x73\0" + result
        export = b"\x04\0" + string(method) + b"\x01" + leb(len(types))
        interface = b"\x01\x42" + leb(len(types)+2) + b"".join(types) + signature + export
        signature = "(param i32 i32) (result i32)" if flag else "(param i32 i32 i32)"
        encoded = "".join(f"\\{b:02x}" for b in name)
        load = f'(import "{files}" "{method}" (func $request {signature}))'
        source = wat.replace("(module", "(module " + load)
        source = source.replace("  (data (i32.const 4)", f'  (data (i32.const 512) "{encoded}")\n  (data (i32.const 4)')
        request = f'i32.const 512 i32.const {len(name)} '
        if flag:
            request += 'call $request i32.eqz if unreachable end'
        else:
            request += 'i32.const 320 call $request i32.const 320 i32.load8_u '
            if not path.exists():
                request += 'i32.eqz if unreachable end'
            else:
                directory = method == "read-directory"
                expected = b"extensions" if directory else name if method == "canonical" else path.read_bytes()
                count = 3 if directory else len(expected)
                word = int.from_bytes(expected[:4], "little")
                ptr = 'i32.const 324 i32.load' + (' i32.load' if directory else '')
                request += f'''if unreachable end
                  i32.const 328 i32.load i32.const {count} i32.ne if unreachable end
                  {ptr} i32.load i32.const {word} i32.ne if unreachable end'''
        bare = compile_core(source.replace("i32.const 40 local.get", request + "\n i32.const 40 local.get"))
        provider = source[:source.index('  (func (export "pen:plugin/codegen')]
        provider = provider.replace('(memory (export "memory") 8)', f'(import "{files}" "memory" (memory 8))')
        provider += f'''(global $n (mut i64) (i64.const 40))
          (func (export "query") (result i64) {request}
            global.get $n i64.const 1 i64.add global.set $n global.get $n))'''
        yield bare, composed_import(lifted_codegen(consumer), compile_core(provider), allocator,
                                    string(files), string(method), interface)


def check_plugins(pen, tmp):
    root = Path(tmp) / "language"
    plugins = root / "plugins"
    plugins.mkdir(parents=True)
    manifest = root / "pen.json"
    settings = {"language": "λ🪶", "x": [2, False]}
    protocol = {"opaque": [{"id": 2, "text": "é"}]}
    project = {
        "compiler": {"plugin": "sample", "settings": settings},
        "plugins": {"sample": {"timeout": 1}},
        "protocol": protocol,
    }
    manifest.write_text(json.dumps(project, indent=2).replace('"settings"', r'"s\u0065ttings"'))
    wat = Path(__file__).with_name("plugin.wat").read_text()
    wasm = plugins / "sample.wasm"

    def compile_wat(source):
        subprocess.run(["wat2wasm", "-", "-o", wasm], input=source, text=True, check=True)

    def invoke(*args, failure=None, timeout=15):
        result = subprocess.run([pen, "codegen", "--project", root, *args],
                                text=True, capture_output=True, timeout=timeout)
        if failure is None:
            assert result.returncode == 0, result.stderr
        else:
            assert result.returncode != 0 and failure in result.stderr, result
        return result

    compile_wat(wat)
    invoke("--check", failure="stale generated file")
    output = root / "gen"
    assert not output.exists()
    invoke()
    assert (output / "schema").read_bytes() == Path("protocol/schema.json").read_bytes()
    assert (output / "settings").read_text() == json.dumps(settings, ensure_ascii=False, separators=(",", ":"))
    assert (output / "extensions").read_text() == json.dumps(protocol, ensure_ascii=False, separators=(",", ":"))
    manifest.write_text(json.dumps({**project, "compiler": {"plugin": "sample", "settings": None},
                                    "protocol": [2**64-1, 1e-6, -0.0, 1e16]}, indent=4))
    invoke()
    assert (output / "settings").read_bytes() == b"{}"
    assert (output / "extensions").read_bytes() == b"[18446744073709551615,1e-6,-0.0,1e+16]"
    manifest.write_text(json.dumps({"compiler": {"plugin": "sample"}}))
    invoke()
    assert (output / "extensions").read_bytes() == b"null"
    manifest.write_text(json.dumps(project, ensure_ascii=False))
    invoke()
    (output / "old").write_bytes(b"stale")
    invoke("--check", failure="gen/old")
    assert (output / "old").exists()
    invoke()
    assert not (output / "old").exists()
    invoke("--check")
    subprocess.run([pen, "codegen", "--check"], cwd=output, check=True, timeout=15)
    rust = Path(tmp) / "host bindings" / "packets.rs"
    invoke("--rust", rust, "--check", failure="stale generated protocol")
    assert not rust.parent.exists()
    invoke("--rust", rust)
    assert rust.read_bytes() == Path("crates/pen-protocol/src/packets.rs").read_bytes()
    rust.write_text("stale")
    invoke("--rust", rust, "--check", failure="stale generated protocol")
    assert rust.read_text() == "stale"
    invoke("--rust", rust, "--schema", "custom.json", failure="built-in protocol")
    assert rust.read_text() == "stale"
    invoke("--rust", rust)
    invoke("--rust", rust, "--check")
    print("[PASS] fixed Rust host bindings, plugin outputs and read-only stale checks")

    private = (wat.replace('"memory"', '"arena"').replace('"cabi_realloc"', '"reserve"')
               .replace('"cabi_post_pen:plugin/codegen@0.4.0#generate"', '"release"')
               .replace('"pen:plugin/codegen@0.4.0#generate"', '"build"'))
    compile_wat("""(module
      (type $t (func (param i64 i32)))
      (table (export "$imports") 1 1 funcref)
      (func (export "0") (type $t) local.get 0 local.get 1 i32.const 0 call_indirect (type $t)))""")
    shim = wasm.read_bytes()
    compile_wat("""(module
      (import "actual" "0" (func (param i64 i32)))
      (import "main" "init" (func $init))
      (import "shim" "$imports" (table 1 1 funcref))
      (start $init)
      (elem (i32.const 0) func 0))""")
    fixup = wasm.read_bytes()
    # Only the import allocator can return 512. The larger codegen
    # arguments must use the separate allocator specified by the lift.
    separate = private.replace("(module", """(module
      (import "system" "query" (func $bytes (param i64 i32)))
      (func (export "reserve-list") (param i32 i32 i32 i32) (result i32)
        local.get 3 i32.const 16 i32.ne if unreachable end i32.const 512)""")
    separate = separate.replace("i32.const 40 local.get", """i64.const 16 i32.const 400 call $bytes
        i32.const 400 i32.load i32.const 512 i32.ne if unreachable end
        i32.const 404 i32.load i32.const 16 i32.ne if unreachable end
        i32.const 40 local.get""")
    compile_wat("""(module (memory (export "arena") 8)
        (func (export "reserve-list") (param i32 i32 i32 i32) (result i32)
          local.get 3 i32.const 16 i32.ne if unreachable end
          i32.const 1 memory.grow i32.const 8 i32.ne if unreachable end i32.const 512))""")
    list_provider = wasm.read_bytes()
    compile_wat(separate.replace('(memory (export "arena") 8)', '')
                .replace('(func (export "reserve-list")', '(import "arena" "arena" (memory 8)) (func (export "reserve-list")'))
    wasm.write_bytes(lifted_codegen(wasm.read_bytes(), list_provider=list_provider))
    invoke("--check")
    # The fixup's start import initializes the selected reactor before
    # its first allocation. Running it twice would also trap.
    initialized = separate.replace('(func (export "reserve-list")', """
      (global $ready (mut i32) (i32.const 0))
      (func (export "init")
        global.get $ready if unreachable end i32.const 1 global.set $ready)
      (func (export "reserve-list")""")
    compile_wat(initialized.replace("global.get $next local.get 3",
                                   "global.get $ready i32.eqz if unreachable end global.get $next local.get 3"))
    wasm.write_bytes(lifted_codegen(wasm.read_bytes(), forwarding=(shim, fixup)))
    invoke("--check")
    compile_wat(separate.replace('"reserve-list"', '"cabi_import_realloc"')
                .replace('"reserve"', '"cabi_export_realloc"').replace('"arena"', '"memory"')
                .replace('"build"', '"pen:plugin/codegen@0.4.0#generate"')
                .replace('"release"', '"cabi_post_pen:plugin/codegen@0.4.0#generate"')
                .replace('"system" "query"', '"wasi:random/random@0.2.0" "get-random-bytes"'))
    invoke("--check")
    print("[PASS] separate codegen and WASI result allocators in a component and core reactor")

    private = private.replace("(module", '(module (import "system" "query" (func $query (result i64)))')
    private = private.replace("i32.const 40 local.get", "call $query i64.const 1 i64.ne if unreachable end i32.const 40 local.get")
    # A name-based lookup would call this decoy instead of the lifted method.
    private = private.rstrip()[:-1] + """
      (func (export "pen:plugin/codegen@0.4.0#generate")
        (param i32 i32 i32 i32 i32 i32) (result i32) unreachable))"""
    compile_wat(private)
    core = wasm.read_bytes()
    wasm.write_bytes(lifted_codegen(core))
    invoke("--check")
    compile_wat(private.replace("call $query i64.const 1", """call $query i64.const 41 i64.ne if unreachable end
        call $query i64.const 42"""))
    consumer = wasm.read_bytes()
    compile_wat("""(module
      (memory 1)
      (func $init i32.const 0 i32.const 40 i32.store)
      (start $init)
      (func $step (export "next") (export "query") (result i64)
        i32.const 0 i32.const 0 i32.load i32.const 1 i32.add i32.store
        i32.const 0 i64.load))""")
    provider = wasm.read_bytes()
    # The sibling's start sets the counter to 40. Two calls across WIT
    # must return 41 then 42 without sharing either reactor's memory.
    nested = composed_clock(lifted_codegen(consumer), provider)
    wasm.write_bytes(nested)
    invoke("--check")
    (output / "schema").unlink()
    invoke()
    assert (output / "schema").read_bytes() == Path("protocol/schema.json").read_bytes()
    # Resolve the host import inside one child, then supply that child's
    # stateful clock to the other. Direct host dispatch would return 1, 1.
    compile_wat("""(module (import "host" "tick" (func $tick (result i64)))
      (global $n (mut i64) (i64.const 40))
      (func (export "query") (result i64)
        global.get $n call $tick i64.add global.set $n global.get $n))""")
    mixed = composed_clock(lifted_codegen(consumer), wasm.read_bytes(), host=True)
    for graph in (mixed, regroup_codegen(mixed, "generate", "generate"),
                  project_clock(mixed, "resolution", "resolution", "resolution")):
        wasm.write_bytes(graph)
        invoke("--check")
    print("[PASS] host-backed sibling generator and projected clock")
    for graph in environment_generators(wat, consumer):
        wasm.write_bytes(graph)
        invoke("--check")
    print("[PASS] sibling generator gets empty environment, arguments and no initial directory")
    shared = Path(tmp) / "shared" / "template"
    shared.parent.mkdir()
    shared.write_bytes(b"protocol template")
    original_manifest = manifest.read_bytes()
    project["plugins"]["sample"]["read"] = ["../shared"]
    manifest.write_text(json.dumps(project))
    for bare, sibling in file_generators(root, consumer, wat, shared):
        for plugin in (bare, sibling):
            wasm.write_bytes(plugin)
            invoke("--check")
    # Reuse the last modules, which require the granted template.
    del project["plugins"]["sample"]["read"]
    manifest.write_bytes(original_manifest)
    for plugin in (bare, sibling):
        wasm.write_bytes(plugin)
        result = subprocess.run([pen, "codegen", "--project", root, "--check"], capture_output=True, timeout=15)
        assert result.returncode and b"unreachable" in result.stderr, result
    print("[PASS] reactor and sibling generator file reads, sorted directory, paths and errors")
    project["plugins"]["sample"]["run"] = {"echo": "/bin/cat"}
    manifest.write_text(json.dumps(project))
    cache = Path(tmp) / "generator cache"
    for plugin in process_generators(wat, consumer):
        wasm.write_bytes(plugin)
        result = subprocess.run([pen, "codegen", "--project", root, "--check"], capture_output=True,
                                env=dict(os.environ, XDG_CACHE_HOME=str(cache)), timeout=15)
        assert result.returncode == 0, result
        assert (cache / "pen/plugins/sample").is_dir()
    del project["plugins"]["sample"]["run"]
    manifest.write_bytes(original_manifest)
    print("[PASS] generator process grants, child resources, pipes, cache and post-close errors")
    # Malformed output types and missing exports must leave files alone.
    (output / "schema").write_text("keep")
    wasm.write_bytes(project_clock(mixed, "resolution", "resolution", "clock-rate"))
    invoke(failure="plugin:")
    wasm.write_bytes(nested.replace(b"contents", b"unusable"))
    invoke(failure="invalid codegen signature")
    wasm.write_bytes(composed_clock(lifted_codegen(consumer), provider.replace(b"query", b"wrong")))
    invoke(failure="plugin:")
    assert (output / "schema").read_text() == "keep"
    wasm.write_bytes(nested)
    invoke()
    print("[PASS] sibling WIT generator, stateful provider and rejected graph publication")
    compile_wat("""(module (import "system" "query" (func $source (result i64)))
      (func (export "query") (export "next") (result i64) call $source))""")
    middle = wasm.read_bytes()
    for depth, project_fields in ((1, False), (2, False), (2, True), (3, True)):
        chain = (provider,) + (middle,) * (depth - 1)
        for alias in (False, True):
            wasm.write_bytes(lifted_codegen(consumer, providers=chain, alias_query=alias, project=project_fields))
            invoke("--check")
    # Exercise shared storage, active data, call_indirect and growth from
    # the other side of a module boundary before returning canonical lists.
    compile_wat("""(module
      (memory (export "arena") 8 32)
      (global $next (export "next") (mut i32) (i32.const 2048))
      (table (export "calls") 1 funcref)
      (func $probe (result i64)
        i32.const 320 i32.load i32.const 77 i32.ne if unreachable end
        i32.const 9 memory.grow i32.const 8 i32.ne if unreachable end
        i32.const 1048576 i32.const 99 i32.store i64.const 42)
      (elem (i32.const 0) func $probe)
      (func (export "query") (result i64)
        i32.const 128 i32.load8_u i32.const 103 i32.ne if unreachable end
        i32.const 320 i32.const 77 i32.store i64.const 41)
      (func (export "reserve") (param i32 i32 i32 i32) (result i32)
        global.get $next global.get $next local.get 3 i32.add global.set $next))""")
    storage = wasm.read_bytes()
    split = private.replace('(memory (export "arena") 8)', """
      (import "system" "arena" (memory 8 32))
      (import "system" "next" (global $next (mut i32)))
      (import "system" "calls" (table 1 funcref))
      (export "arena" (memory 0))
      (type $probe (func (result i64)))""").replace('(global $next (mut i32) (i32.const 2048))', '')
    split = split.replace("call $query i64.const 1 i64.ne if unreachable end", """global.get $next i32.const 2048 i32.le_u if unreachable end
        call $query i64.const 41 i64.ne if unreachable end
        i32.const 0 call_indirect (type $probe) i64.const 42 i64.ne if unreachable end
        i32.const 1048576 i32.load i32.const 99 i32.ne if unreachable end""")
    for with_clock in (False, True):
        source = split
        if with_clock:
            source = source.replace('(module', '(module (import "timer" "query" (func $clock (result i64)))')
            source = source.replace('call $query', 'call $clock i64.eqz if unreachable end call $query')
        for projected in (False, True):
            compile_wat(source.replace('"system" "', '"system" "via-') if projected else source)
            shared_core = wasm.read_bytes()
            for owner in (False, True):
                for alloc in (False, True):
                    shared = owner, alloc, projected, with_clock
                    wasm.write_bytes(lifted_codegen(shared_core, providers=(storage,), shared=shared))
                    invoke("--check")
    # Failure at link time or post-return must leave existing files intact.
    (output / "schema").write_bytes(b"keep")
    # Rust traps on a lowered call during canonical allocation or cleanup.
    for marker in ("global.get $next local.get 2", "i32.const 0 i32.const 0 global.get"):
        for linked in (False, True):
            invalid = (source if linked else private).replace(marker,
                        ("call $clock drop " if linked else "call $query drop ") + marker)
            compile_wat(invalid)
            options = dict(providers=(storage,), shared=(False, True, False, True)) if linked else {}
            wasm.write_bytes(lifted_codegen(wasm.read_bytes(), **options))
            invoke(failure="cannot leave component instance")
            assert (output / "schema").read_bytes() == b"keep"
    for candidate, failure in (
        (split.replace("(memory 8 32)", "(memory 8 16)"), "memory import mismatch"),
        (split.replace('release") (param i32)', 'release") (param i32) unreachable'), "trapped"),
        (split.rstrip()[:-1] + " (func $fail unreachable) (start $fail))", "private core module"),
    ):
        compile_wat(candidate)
        wasm.write_bytes(lifted_codegen(wasm.read_bytes(), providers=(storage,), shared=(False,) * 4))
        invoke(failure=failure)
        assert (output / "schema").read_bytes() == b"keep"
    (output / "schema").write_bytes(Path("protocol/schema.json").read_bytes())
    print("[PASS] shared memory growth, table, mutable global, WASI, cross-module allocators and failed publication")
    # A bad helper must fail before publication, including a start
    # function that consumes the deadline before the first exported call.
    for body, failure in (
        ("(func (export \"query\") (result i32) i32.const 41)", "function import type mismatch"),
        ("(func (export \"query\") (result i64) unreachable)", "private core module"),
        ("(func $spin (loop br 0)) (start $spin) (func (export \"query\") (result i64) i64.const 41)",
         "execution interrupted"),
    ):
        compile_wat(f"(module {body})")
        wasm.write_bytes(lifted_codegen(consumer, providers=(wasm.read_bytes(),)))
        invoke(failure=failure)
    print("[PASS] private core memory, start, direct and aliased calls, chaining, traps and deadline")
    projected = project_clock(lifted_codegen(core), "resolution", "clock-rate", "clock-rate")
    wasm.write_bytes(projected)
    invoke("--check")
    wasm.write_bytes(project_clock(projected, "resolution", "tick-width", "tick-width"))
    invoke("--check")
    # A missing binding cannot fall through to a public method of the same name.
    wasm.write_bytes(project_clock(lifted_codegen(core), "resolution", "resolution", "clock-rate"))
    invoke(failure="missing forwarded method")
    print("[PASS] host method projection, nested renaming and omitted clock binding")
    hidden = regroup_codegen(lifted_codegen(core, regroup=True), "generate", "emit")
    wasm.write_bytes(hidden)
    invoke("--check", failure="missing export pen:plugin/codegen@0.4.0#generate")
    wasm.write_bytes(regroup_codegen(hidden, "emit", "generate"))
    invoke("--check")
    print("[PASS] component method hidden and re-exported across two wrapper instances")
    wasm.write_bytes(lifted_codegen(core).replace(b"wasi:clocks/monotonic-clock@0.2.0",
                                                 b"wasi:clocks/monotonic-clock@0.3.0"))
    invoke(failure="failed or unsupported WASI call")
    # The private import looks like a valid WASI call but the component
    # supplies resolution. Dispatching by spelling would return the time.
    clock = "wasi:clocks/monotonic-clock@0.2.0"
    compile_wat(private.replace('"system" "query"', f'"{clock}" "now"'))
    wasm.write_bytes(lifted_codegen(wasm.read_bytes(), module=clock, field="now"))
    invoke("--check")
    wasm.write_bytes(lifted_codegen(core, other_memory=True))
    # The method populated a different memory. Rust accepts the component
    # and reports the empty strings read from the selected memory as stale.
    invoke("--check", failure="stale generated file")
    compile_wat(private.replace('release") (param i32)', 'release") (param i32) unreachable'))
    wasm.write_bytes(lifted_codegen(wasm.read_bytes()))
    invoke(failure="trapped")
    print("[PASS] component resolves private imports, method, memory, allocator and post-return")
    for encoding in (1, 2):
        compile_wat(wide_codegen(private, encoding))
        wasm.write_bytes(lifted_codegen(wasm.read_bytes(), encoding=encoding))
        invoke("--check")
    compile_wat(wide_codegen(private, 1, malformed=True))
    wasm.write_bytes(lifted_codegen(wasm.read_bytes(), encoding=1))
    invoke(failure="invalid generated file path")
    print("[PASS] canonical UTF-16 and compact string arguments, results and rejected lone surrogate")

    # Initialization must happen once and before the first allocation.
    init = """(global $ready (mut i32) (i32.const 0))
      (func (export "cm32p2_initialize")
        global.get $ready if unreachable end i32.const 1 global.set $ready)"""
    standard = standard32(wat).replace("(module", "(module " + init)
    compile_wat(standard.replace("global.get $next local.get 3",
                                 "global.get $ready i32.eqz if unreachable end global.get $next local.get 3"))
    invoke("--check")
    compile_wat(standard.replace('generate_post") (param i32)', 'generate_post") (param i32) unreachable'))
    invoke(failure="trapped")
    print("[PASS] Standard32 initialization, generation and post-return")
    (output / "schema").write_bytes(b"keep")
    compile_wat(wat.replace("gen/settings", "../escape-me"))
    invoke(failure="invalid generated file path")
    assert (output / "schema").read_bytes() == b"keep"
    assert not (root.parent / "escape-me").exists()
    compile_wat(wat.replace("@0.4.0", "@0.3.0"))
    invoke(failure="missing export")
    compile_wat(wat.replace("i32.const 40 local.get", "(loop br 0) i32.const 40 local.get"))
    invoke(failure="deadline exceeded")
    print("[PASS] Wasm plugin selection, settings, post-return, freshness, paths, version and deadline")

    wasi = Path(__file__).with_name("plugin_wasi.wat").read_text()
    compile_wat(wasi)
    result = invoke()
    assert result.stderr.splitlines() == ["second", "first λ", "\0" * 5 + "�"], result
    assert "second" not in result.stdout and "first" not in result.stdout
    drop = "local.get $network call $release-net"
    compile_wat(wasi.replace(drop, f"{drop} {drop}"))
    invoke(failure="[resource-drop]network")
    compile_wat(wasi.replace("local.get $network i32.const 560", "call $in i32.const 560"))
    invoke(failure="resolve-addresses")
    print("[PASS] WASI denied TCP, UDP and name lookup, stale and wrong-kind network handles")
    compile_wat(wasi.replace("local.get $subscription call $release", "local.get $input call $close"))
    invoke(failure="[resource-drop]input-stream")
    compile_wat(wasi.replace("i64.const 3 i32.const 80 call $blocking-zero",
                             "i64.const 4097 i32.const 80 call $blocking-zero"))
    invoke(failure="blocking-write-zeroes-and-flush")
    print("[PASS] WASI preopens, closed input, stream subscriptions, splice, zeroes and log encoding")
    # Block on the 60-second timer alone. Its wait must honor timeout=1.
    compile_wat(wasi.replace("i32.const 68 i32.load call $block", "i32.const 64 i32.load call $block"))
    invoke(failure="deadline exceeded")
    print("[PASS] WASI clocks, timed poll, line buffering, environment, seed and random bytes")

    # A compiler plugin can generate virtual source with a nested Wasm module.
    # A fresh mutable global and non-float bits must survive two round trips.
    def generator(body, *, imports="", tag=5, trap=False, error=None):
        guest = f'''(module {imports}
            (memory (export "squid:memory") 1)
            (global $used (mut i32) (i32.const 0))
            (func (export "squid:reset") (param i32) (result i32) i32.const 0)
            (func (export "squid:allocate") (param i32) (result i32) i32.const 4096)
            (func (export "generate") (param i32) (result i32)
              global.get $used if unreachable end i32.const 1 global.set $used {body}))'''
        module = root / "generator.wasm"
        subprocess.run(["wat2wasm", "-", "-o", module], input=guest, text=True, check=True)
        def section(payload):
            return bytes([0, len(payload)]) + payload
        data = module.read_bytes() + section(b"\x09squid:abi\x08\x01\x08generate" + bytes([tag, 5, 0]))
        if trap:
            data += section(b"\x0bsquid:traps\x01" + struct.pack("<IBIIII", 1, 1, 4, 12, 34, 4) + b"oops")
        encoded = "".join(f"\\{b:02x}" for b in data)
        reactor = wat.replace("(module", '''(module
          (import "pen:plugin/guest@0.4.0" "run-u32-packet"
            (func $run (param i32 i32 i32 i32 i32 i32 i32)))
          (data (i32.const 256) "generate")
          (data (i32.const 512) "''' + encoded + '")')
        request = f'''i32.const 288 i32.const 0xffc00123 i32.store
            i32.const 512 i32.const {len(data)} i32.const 256 i32.const 8
            i32.const 288 i32.const 1 i32.const 320 call $run'''
        call = request
        if error is None:
            call += '''
              i32.const 320 i32.load8_u if unreachable end
              i32.const 328 i32.load i32.const 1 i32.ne if unreachable end
              i32.const 324 i32.load i32.load i32.const 0xffc00123 i32.ne if unreachable end'''
            # Reuse the same plugin buffer for an equal-length second guest
            # returning a null array, then restore the first. Neither the hot
            # module nor an older cached body may reuse instance globals.
            assert module.read_bytes().endswith(b"\x20\0\x0b")
            opcode = 512 + len(module.read_bytes()) - 3
            bad = request + """
              i32.const 320 i32.load8_u i32.eqz if unreachable end
              i32.const 324 i32.load8_u if unreachable end"""
            call = f"""{call}
              {call}
              i32.const {opcode} i32.const 0x41 i32.store8
              {bad}
              i32.const {opcode} i32.const 0x20 i32.store8
              {call}"""
        else:
            call += f'''
              i32.const 320 i32.load8_u i32.eqz if unreachable end
              i32.const 324 i32.load8_u i32.const {error} i32.ne if unreachable end'''
            if trap:
                call += '''
                  i32.const 336 i32.load8_u i32.eqz if unreachable end
                  i32.const 348 i32.load i32.load i32.const 0x73706f6f i32.ne if unreachable end
                  i32.const 356 i32.load i32.const 4 i32.ne if unreachable end
                  i32.const 360 i32.load i32.const 12 i32.ne if unreachable end
                  i32.const 364 i32.load i32.const 34 i32.ne if unreachable end'''
        compile_wat(reactor.replace("i32.const 40 local.get", call + "\n i32.const 40 local.get"))
        invoke()

        # Reuse the same result checks across a second WIT boundary.
        # Each read of the sibling clock calls the nested guest.
        compile_wat(wat)
        allocator = wasm.read_bytes()
        provider = reactor[:reactor.index('  (func (export "pen:plugin/codegen')]
        provider = provider.replace('(memory (export "memory") 8)',
                                    '(import "pen:plugin/guest@0.4.0" "memory" (memory 8))')
        compile_wat(provider + """
          (global $n (mut i64) (i64.const 40))
          (func (export "query") (result i64)
          """ + call + """
            global.get $n i64.const 1 i64.add global.set $n global.get $n))""")
        wasm.write_bytes(composed_stage(lifted_codegen(consumer), wasm.read_bytes(), allocator))
        invoke("--check")

    generator("local.get 0")
    generator("local.get 0", imports='(import "env" "no" (func))', error=0)
    generator("local.get 0", tag=6, error=0)
    generator("i32.const 65532 i32.const 3 i32.store i32.const 65532", error=0)
    generator("unreachable", error=1)
    generator("i32.const 772 i32.const 1 i32.store unreachable", error=1, trap=True)
    print("[PASS] Stage-0 U32 packets, guest isolation, ABI and trap provenance in a reactor and sibling graph")

    component = os.getenv("PEN_TEST_COMPONENT")
    if component:
        project["plugins"]["sample"] = {"wasm": str(Path(component).resolve())}
        project.pop("protocol")
        manifest.write_text(json.dumps(project))
        # The complete repository plugin generates eight large source files.
        # Give it the same wall time as creating the starter below.
        invoke(timeout=30)
        invoke("--check", timeout=30)
        assert (root / "pen/protocol.sq").stat().st_size > 1000
        wasm.write_bytes(adapter_first(component))
        project["plugins"]["sample"] = {"wasm": str(wasm.resolve())}
        manifest.write_text(json.dumps(project))
        invoke("--check", timeout=30)
        print("[PASS] repository Squid component with application and adapter in either order")
        # Keep the public WIT surface intact while changing private names
        # on both sides of the alias sections in the wit-component output.
        renamed = wasm.read_bytes().replace(b"pen:plugin/codegen@0.4.0#", b"wasm.entry/codegen@0.4.0#")
        assert renamed != wasm.read_bytes()
        wasm.write_bytes(renamed.replace(b"cabi_realloc", b"alloc_buffer"))
        invoke("--check", timeout=30)
        # Select the actual nested instance even when an unused copy of
        # the same component precedes it. A renamed import must fail closed.
        base = Path(component).read_bytes()
        nested = forwarding_component(forwarding_component(base), decoy=base)
        wasm.write_bytes(nested)
        invoke("--check", timeout=30)
        wasm.write_bytes(private_wrapper(base))
        invoke("--check", timeout=30)
        wrong = nested.replace(b"pen:plugin/files@", b"pen:plugin/fault@", 1)
        assert wrong != nested
        wasm.write_bytes(wrong)
        invoke("--check", failure="component forwarding")
        print("[PASS] nested Squid interfaces, unused component and mismatched import")
        check_starter(pen, Path(tmp), component)
        checkout = os.getenv("PEN_TEST_SQUID_DIR")
        if checkout:
            check_resources(pen, Path(tmp), component, Path(checkout).resolve())


def core_sections(data):
    pos = 8
    while pos < len(data):
        size, start = read_leb(data, pos + 1)
        yield data[pos], start, start + size
        pos = start + size


def private_compiler(component, trap=False):
    """Change only the private linkage in a real wit-component output."""
    data = bytearray(Path(component).read_bytes())
    original = b"pen:plugin/compiler@0.4.0#[dtor]session"
    renamed = b"wasm.entry/compiler@0.4.0#[dtor]session"

    def rename(args):
        return args.replace(b"pen:plugin/", b"wasm.entry/").replace(b"wasi:", b"host:")

    found = False
    for kind, start, end in core_sections(data):
        if kind == 2:
            data[start:end] = rename(data[start:end])
        elif kind == 6:
            data[start:end] = data[start:end].replace(original, renamed)
        elif kind == 1 and original in data[start:end]:
            core = data[start:end]
            sections = {k: (a, b) for k, a, b in core_sections(core)}
            a, b = sections[2]
            core[a:b] = rename(core[a:b])
            a, b = sections[7]
            name = core.index(original, a, b)
            core[name:name + len(original)] = renamed
            found = True
            if trap:
                # The reactor imports only functions. Keep the body length
                # fixed so all section sizes and export indices stay intact.
                imports, _ = read_leb(core, sections[2][0])
                index, _ = read_leb(core, name + len(original) + 1)
                count, pos = read_leb(core, sections[10][0])
                assert imports <= index < imports + count
                for _ in range(index - imports + 1):
                    size, body = read_leb(core, pos)
                    pos = body + size
                assert size >= 3
                core[body:pos] = b"\0\0" + b"\x01" * (size - 3) + b"\x0b"
            data[start:end] = core
    assert found
    return data


def check_resources(pen, tmp, component, checkout):
    plugins = tmp / "private compiler"
    plugins.mkdir()
    module = plugins / "squid.wasm"
    env = {**os.environ, "PEN_PLUGINS": str(plugins)}
    game = tmp / "sessions"
    original = private_compiler(component)
    module.write_bytes(private_wrapper(original))
    subprocess.run([pen, "new", game, "--squid", checkout], env=env, check=True, timeout=30)
    cmd = [pen, "compile", "--project", game]
    subprocess.run(cmd, check=True, env=env, timeout=30)
    output = game / ".pen/runtime/game.wasm"
    expected = output.read_bytes()
    subprocess.run([pen, "test-squid", "--project", game], env=env, check=True, timeout=30)
    broken = private_compiler(component, trap=True)
    module.write_bytes(forwarding_component(original, tests=broken))
    subprocess.run([pen, "test-squid", "--project", game], env=env, check=True, timeout=30)
    print("[PASS] discovery and compiler in separate component instances")
    module.write_bytes(broken)
    result = subprocess.run(cmd, env=env, text=True, capture_output=True, timeout=30)
    assert result.returncode and "[dtor]session trapped" in result.stderr, result
    assert output.read_bytes() == expected
    print("[PASS] private compiler handles, guest tests and session destructor trap")

    # The linker can retain parameter labels for diagnostics. A change to
    # a function's parameter label is compatible. A renamed variant case
    # in the result is a different public interface.
    def relabel(before, after):
        updated = bytearray(original)
        for kind, a, b in core_sections(original):
            if kind == 7:
                updated[a:b] = original[a:b].replace(before, after)
        assert updated != original and len(updated) == len(original)
        return forwarding_component(updated, sibling=True)

    module.write_bytes(relabel(b"\x05built", b"\x05wrong"))
    result = subprocess.run(cmd, env=env, text=True, capture_output=True, timeout=60)
    assert result.returncode and "mismatch" in result.stderr, result
    assert output.read_bytes() == expected
    module.write_bytes(relabel(b"\x40\x01\x07program", b"\x40\x01\x07project"))
    output.unlink()
    subprocess.run(cmd, check=True, env=env, timeout=60)
    assert output.read_bytes() == expected
    trial = [pen, "test-squid", "--project", game, "--filter", "cube"]
    result = subprocess.run(trial, env=env, capture_output=True, text=True, timeout=60)
    assert result.returncode == 0 and "1 passed, 0 failed" in result.stderr, result
    # A failed destructor cannot replace an existing, different game.
    output.write_bytes(b"previous output")
    module.write_bytes(forwarding_component(broken, sibling=True))
    result = subprocess.run(cmd, env=env, text=True, capture_output=True, timeout=60)
    assert result.returncode and "[dtor]session trapped" in result.stderr, result
    assert output.read_bytes() == b"previous output"
    print("[PASS] sibling compiler, filtered test overlays and failure before publication")


def check_starter(pen, tmp, component):
    installed = tmp / "starter plugins"
    installed.mkdir()
    shutil.copyfile(component, installed / "squid.wasm")
    env = {**os.environ, "PEN_PLUGINS": str(installed)}
    env.pop("PEN_SQUID", None)
    root = tmp / "starter"
    checkout = root / "squid-lang"
    (checkout / "std").mkdir(parents=True)
    (checkout / "std/prelude.sq").touch()
    compiler = checkout / "compiler-goose/build/squidc-goose"
    compiler.parent.mkdir(parents=True)
    compiler.touch()
    game = root / "games" / "Cube Game"
    subprocess.run([pen, "new", game, "--plugin", "squid"], env=env, check=True, timeout=30)
    config = json.loads((game / "pen.json").read_text())
    assert config["compiler"]["settings"]["std"] == "../../squid-lang/std"
    assert (game / config["plugins"]["squid"]["run"]["squidc"]).resolve() == compiler
    assert (game / "README.md").read_text().startswith("# Cube Game\n")
    assert (game / "tests/game.sq").is_file() and (game / "pen/program.sq").is_file()
    subprocess.run([pen, "codegen", "--check", "--project", game], env=env, check=True, timeout=30)
    (game / "src/game.sq").write_text("preserve")
    result = subprocess.run([pen, "new", game, "--squid", checkout], env=env, capture_output=True)
    assert result.returncode and (game / "src/game.sq").read_text() == "preserve"
    packed = checkout / "generated/compiler/squidc.gz"
    packed.parent.mkdir(parents=True)
    packed.touch()
    compiler.unlink()
    target = root / "other"
    subprocess.run([pen, "new", target, "--squid", checkout], env=env, check=True, timeout=30)
    config = json.loads((target / "pen.json").read_text())
    assert (target / config["plugins"]["squid"]["run"]["squidc"]).resolve() == packed
    print("[PASS] Squid starter, relative compiler grants, binding freshness and existing files")


def check_diagnostics(pen, project, source, expected):
    # Return two canonical diagnostic records, one at the entry and one
    # generated by an asset recipe. Post-return destroys the original bytes.
    plugin = project / "custom.wasm"
    original = plugin.read_bytes()
    source_text = "fn main() {\r\n    let café: u32 = true;\r\n}\r\n"
    start = source_text.encode().index(b"true")
    details = json.dumps({
        "virtual_source": "let k = 1\nlet n = k\n",
        "origin_kind": "moved", "origin_start": 4, "origin_end": 5,
        "provenance": {"stage": "stage0", "phase": "generated_source",
                       "input": "/src/tile.png", "generator": "/tools/tiles.wasm"},
    })
    block = bytearray(512)
    strings = bytearray()

    def string(at, text):
        raw = text.encode()
        struct.pack_into("<II", block, at, 1536 + len(strings), len(raw))
        strings.extend(raw)

    def option(at, text):
        block[at] = 1
        string(at + 4, text)

    string(16, "E0308")
    struct.pack_into("<II", block, 24, start, start + 4)
    string(32, "mismatched types")
    option(52, "Use an integer literal")
    option(64, "rustc --explain E0308")
    string(76, "/generated/tile.rs")
    string(76 + 16, "moved")
    struct.pack_into("<II", block, 76 + 24, 18, 19)
    string(76 + 32, "invalid reference")
    option(76 + 40, details)
    data = "".join(f"\\{b:02x}" for b in block + strings)
    wat = Path(__file__).with_name("compiler.wat").read_text()
    wat = wat.replace("(data (i32.const 640)", f'(data (i32.const 1024) "{data}")\n  (data (i32.const 640)')
    wat = wat.replace("    global.get $path global.get $len i32.const 128 call $read", """
    i32.const 1024 global.get $path i32.store
    i32.const 1028 global.get $len i32.store
    i32.const 804 i32.const 1 i32.store8
    i32.const 808 i32.const 1024 i32.store
    i32.const 812 i32.const 2 i32.store
    i32.const 800 return""").replace("    i32.const 1 global.set $released", """
    i32.const 1024 i32.const 0 i32.const 2048 memory.fill
    i32.const 1 global.set $released""")
    try:
        source.write_bytes(source_text.encode())
        subprocess.run(["wat2wasm", "-", "-o", plugin], input=wat, text=True, check=True)
        for command in ("compile", "test-guest"):
            run = subprocess.run([pen, command, "--project", project], capture_output=True, text=True, timeout=15)
            assert run.returncode, run
            log = run.stderr
            if command == "compile":
                assert "input.bin:2:21: [E0308] (E0308) mismatched types" in log, log
                assert "let café: u32 = true;" in log and "^^^^ e0308" in log, log
            else:
                assert "input.bin:1:8:" in log and "1 | overlay" in log and "café" not in log, log
            assert "fix: Use an integer literal" in log and "doc: rustc --explain E0308" in log, log
            assert "from tile.png via tiles.wasm (stage0 generated_source)" in log, log
            assert "1 | let k = 1" in log and "- moved here" in log and "2 | let n = k" in log, log
            assert (project / ".pen/runtime/game.wasm").read_bytes() == expected
    finally:
        source.write_bytes(expected)
        plugin.write_bytes(original)
    print("[PASS] plugin diagnostics, Unicode columns, overlay text, related spans and generated source")


def invalid_functions(module):
    """Keep the original ABI and declarations, change the first function body."""
    parts = [(sid, module[a:b]) for sid, a, b in core_sections(module)]
    code = next(data for sid, data in parts if sid == 10)
    _, offset = read_leb(code, 0)
    size, start = read_leb(code, offset)

    def replace(payload):
        return module[:8] + b"".join(section(sid, payload if sid == 10 else data)
                                  for sid, data in parts)

    yield replace(b"\0"), "missing function body"
    for body, error in [
        (b"\x00\x00", "invalid function body length"),
        (b"\x00\x00\x0b\x01", "invalid function body length"),
        (b"\x00\x02", "invalid block type"),
        (b"\x00\x00\x20" + leb(65536) + b"\x1a\x0b", "local index OOB"),
        (b"\x00\x02\x40\x0c\x02\x0b\x0b", "br depth out of range"),
        (b"\x00\x04\x40\x05\x05\x0b\x0b", "unexpected else"),
    ]:
        yield replace(code[:offset] + leb(len(body)) + body + code[start + size:]), error


def check_compiler(pen, tmp, game):
    project = Path(tmp) / "compiled with spaces"
    installed = Path(tmp) / "shared plugins"
    installed.mkdir()
    plugin = installed / "sample.wasm"
    manifest = project / "pen.json"
    subprocess.run([pen, "new", project, "--plugin", "sample", "--entry", "src/input.bin"], check=True)
    source = project / "src/input.bin"
    expected = Path(game).read_bytes()
    source.write_bytes(expected)
    subprocess.run(["wat2wasm", Path(__file__).with_name("compiler.wat"), "-o", plugin], check=True)

    def invoke(*args, failure=None):
        result = subprocess.run([pen, "compile", "--project", project, *args],
                                env={**os.environ, "PEN_PLUGINS": str(installed)},
                                text=True, capture_output=True, timeout=10)
        if failure is None:
            assert result.returncode == 0, result.stderr
        else:
            assert result.returncode != 0 and failure in result.stderr, result

    invoke()
    output = project / ".pen/runtime/game.wasm"
    assert output.read_bytes() == expected
    # Validation at publication and the interpreter's full decoder must
    # reject the same malformed code. Keep the last working game on disk.
    for broken, error in invalid_functions(expected):
        source.write_bytes(broken)
        invoke(failure=error)
        assert output.read_bytes() == expected
        result = subprocess.run([pen, "inspect", source], text=True, capture_output=True, timeout=10)
        assert result.returncode and error in result.stderr, result
    source.write_bytes(expected)

    # Representation zero is valid, distinct from the host resource handle.
    original = plugin.read_bytes()
    standard = standard32(Path(__file__).with_name("compiler.wat").read_text())
    standard = standard.replace("(module", """(module
      (import "cm32p2|_ex_pen:plugin/compiler@0.4" "session_new" (func $new (param i32) (result i32)))""")
    standard = standard.replace("i32.const 17 i32.store", "i32.const 0 call $new i32.store")
    standard = standard.replace("local.get 0 i32.const 17 i32.ne", "local.get 0")
    subprocess.run(["wat2wasm", "-", "-o", plugin], input=standard, text=True, check=True)
    output.unlink()
    invoke()
    assert output.read_bytes() == expected
    plugin.write_bytes(original)
    print("[PASS] Standard32 compiler imports, zero-valued resource and private file reads")
    # An explicit checkout path wins over a working installed compiler.
    config = json.loads(manifest.read_text())
    config["plugins"] = {"sample": {"wasm": "custom.wasm"}}
    manifest.write_text(json.dumps(config))
    invoke(failure="custom.wasm")
    plugin.rename(project / "custom.wasm")
    invoke()
    # Discovery from a subdirectory, with separate game and tools entries.
    nested = project / "src/assets"
    config["compiler"]["devtools"] = "src/tools.bin"
    manifest.write_text(json.dumps(config))
    tools = project / "src/tools.bin"
    tools.write_bytes(expected)
    result = subprocess.run([pen, "check"], cwd=nested, text=True, capture_output=True, timeout=15)
    assert result.returncode == 0 and "0 error(s)" in result.stdout, result
    assert output.with_name("devtools.wasm").read_bytes() == expected
    tools.write_bytes(b"bad")
    assert subprocess.run([pen, "check", "--project", nested], capture_output=True, timeout=15).returncode != 0
    assert output.with_name("devtools.wasm").read_bytes() == expected
    result = subprocess.run([pen, "check", "--assets-only"], cwd=nested, text=True, capture_output=True, timeout=15)
    assert result.returncode == 0 and "compiled" not in result.stderr, result
    del config["compiler"]["devtools"]
    manifest.write_text(json.dumps(config))
    result = subprocess.run([pen, "run", "--frames", "1", "--data", project / "data"], cwd=nested,
                            text=True, capture_output=True, timeout=15)
    assert result.returncode == 0 and "compiled" in result.stderr and result.stdout.startswith("frames=1 "), result
    print("[PASS] implicit checkout, compiler entry, separate dev tools and assets-only check")
    # Explicit project commands must use the new module, even with an old
    # published bundle in the same directory. Exercise ordinary stdout after
    # a compiler that never starts a process.
    output.unlink()
    stale = project / "game.wasm"
    stale.write_bytes(b"stale")
    launch = [pen, "run", "--project", project, "--frames", "1", "--data", project / "data"]
    result = subprocess.run(launch, text=True, capture_output=True, timeout=15)
    assert result.returncode == 0 and result.stdout.startswith("frames=1 "), result
    assert output.read_bytes() == expected
    output.unlink()
    package = project / "fresh.tar"
    subprocess.run([pen, "build", "--no-optimize", "--project", project, "--out", package],
                   check=True, timeout=15)
    with tarfile.open(package) as archive:
        assert archive.extractfile("game/game.wasm").read() == expected
    assert stale.read_bytes() == b"stale"
    stale.unlink()
    check_publication(pen, project, expected)
    check_stores(pen, project)

    source.write_bytes(b"\0asm\1\0\0\0")
    invoke(failure="missing Pen guest ABI")
    result = subprocess.run(launch, text=True, capture_output=True, timeout=15)
    assert result.returncode != 0 and "missing Pen guest ABI" in result.stderr, result
    assert not result.stdout and output.read_bytes() == expected
    launch[2] = "--game"
    result = subprocess.run(launch, text=True, capture_output=True, timeout=15)
    assert result.returncode == 0 and result.stdout.startswith("frames=1 "), result
    print("[PASS] project compilation before launch and packaging, stale bundle and failed builds")

    # A compiler that imports the first file of a directory by sorted name.
    # The adjacent library with the same prefix must stay outside the grant.
    local = project / "local"
    library = Path(tmp) / "shared library"
    neighbor = Path(tmp) / "shared library extra"
    for folder in (local, library, neighbor):
        folder.mkdir()
        (folder / "z.bin").write_bytes(b"not Wasm")
        (folder / "a.bin").write_bytes(expected)
    source.write_bytes(bytes(local))
    invoke()
    source.write_bytes(bytes(project / ".." / library.name))
    invoke(failure="path unavailable")
    config["plugins"]["sample"]["read"] = ["../shared library"]
    manifest.write_text(json.dumps(config))
    invoke()
    assert output.read_bytes() == expected
    source.write_bytes(bytes(neighbor))
    invoke(failure="path unavailable")
    source.write_bytes(bytes(library / ".." / neighbor.name))
    invoke(failure="path unavailable")
    print("[PASS] compiler imports, canonical checkout and explicit library read roots")

    source.write_bytes(expected)
    config["compiler"]["settings"] = {"echo": True}
    config["plugins"]["sample"]["run"] = {"echo": "/bin/cat"}
    manifest.write_text(json.dumps(config))
    invoke()
    assert output.read_bytes() == expected
    helper = project / "echo version=1"
    config["plugins"]["sample"]["run"]["echo"] = helper.name
    manifest.write_text(json.dumps(config))
    invoke(failure="cannot start granted program")
    helper.write_text(
        "#!/bin/sh\n"
        '[ "$LANGUAGE_MODE" = "one=two" ] && [ "$1" = "-u" ] && [ "$#" = 1 ] || exit 2\n'
        "printf '\\377' >&2\nexec /bin/cat\n"
    )
    helper.chmod(0o755)
    invoke()
    assert output.read_bytes() == expected
    packed = project / "packed echo.gz"
    packed.write_bytes(gzip.compress(Path("/bin/cat").read_bytes()))
    config["plugins"]["sample"]["run"]["echo"] = packed.name
    manifest.write_text(json.dumps(config))
    invoke()
    assert output.read_bytes() == expected
    damaged = bytearray(packed.read_bytes())
    damaged[-8] ^= 1
    packed.write_bytes(damaged)
    invoke(failure="cannot unpack granted program")
    assert output.read_bytes() == expected
    config["plugins"]["sample"]["run"]["echo"] = "/bin/cat"
    del config["compiler"]["settings"]
    manifest.write_text(json.dumps(config))
    print("[PASS] plugin process grants, arguments, binary short reads, stderr and closed input")

    check_diagnostics(pen, project, source, expected)

    # Keep one compiler session across rejection and recovery. No explicit
    # compiler command runs between edits. Wait for the watch baseline first.
    log = Path(tmp) / "watch.log"
    def wait_for_build(count):
        deadline = time.monotonic() + 15
        while watcher.poll() is None and time.monotonic() < deadline:
            if log.read_text().count("watching for changes") >= count:
                return
            time.sleep(0.05)
        raise AssertionError(log.read_text())

    with log.open("wb") as stream:
        watcher = subprocess.Popen([pen, "compile", "--watch", "--project", project],
                                   stderr=stream, start_new_session=True)
        try:
            wait_for_build(1)
            source.write_bytes(b"?")
            wait_for_build(2)
            assert "build rejected" in log.read_text() and output.read_bytes() == expected
            # A plugin may answer successfully with an incomplete module.
            source.write_bytes(b"not a module")
            wait_for_build(3)
            assert "invalid game module" in log.read_text() and output.read_bytes() == expected
            changed = expected + b"\0\x05\x04edit"
            source.write_bytes(changed)
            wait_for_build(4)
            assert output.read_bytes() == changed
        finally:
            watcher.terminate()
            try:
                status = watcher.wait(timeout=10)
            except subprocess.TimeoutExpired:
                os.killpg(watcher.pid, signal.SIGKILL)
                watcher.wait()
                raise
            assert status == 0, log.read_text()
    source.write_bytes(expected)
    invoke()
    print("[PASS] incremental compile, rejected edit, recovery and watcher shutdown")

    modes = [()]
    if Path(pen).resolve().with_name("test-aot").is_file():
        modes.append(("--aot",))

    def trial(tag, words, message, *, fails=False, trap="", extra=()):
        # Real Wasm guest with Unit parameter and an ABI-declared return value.
        # Both passing and failing report functions return the same pointer.
        packed = struct.pack("<I", len(words))
        packed += struct.pack("<" + ("f" if tag == 6 else "I") * len(words), *words)
        raw = "".join(f"\\{b:02x}" for b in packed)
        code = f"{trap} unreachable" if trap else "i32.const 16"
        wat = f'''(module (memory 1) (data (i32.const 16) "{raw}")
                    (func (export "spec_trial") (param i32) (result i32) {code}))'''
        # Ubuntu 24.04's WABT requires a real output path.
        subprocess.run(["wat2wasm", "-", "-o", source], input=wat.encode(), check=True)
        module = source.read_bytes()
        def custom(payload):
            return bytes([0, len(payload)]) + payload
        module += custom(b"\x09squid:abi\x08\x01\x0aspec_trial\x00" + bytes([tag, 0]))
        if trap:
            module += custom(b"\x0bsquid:tests\x01\x01\x01\x0aspec_trial\x00\x00\x01")
        source.write_bytes(module)
        for mode in modes:
            result = subprocess.run([Path(pen).resolve(), "test-guest", "--project", ".", *mode, *extra],
                                    cwd=project, text=True, capture_output=True, timeout=10)
            assert result.returncode == int(fails) and message in result.stderr, result
            assert output.read_bytes() == expected and source.read_bytes() == module

    magic = 0x42545354
    trial(5, [magic, 1, 1, 0], "1 passed, 0 failed")
    if len(modes) > 1:
        check_checkout_cache(pen, project, source)
    check_reference_suite(pen, project, manifest, config, source, modes)
    trial(5, [magic, 1, 1, 0], "0 passed, 0 failed", extra=("--filter", "other"))
    trial(5, [magic, 1, 0, 1, 3, 98, 97, 100, 0, 0, 0, 0], "bad", fails=True)
    trial(5, [magic, 1, 0, 1], "malformed check report", fails=True)
    trial(6, [1, 1, 1, 1, 42, 1, 7], "expected 42.0 got 7.0", fails=True)
    for loop in ("(loop br 0)", "(loop local.get 0 br_table 0 0)"):
        trial(2, [], "execution deadline exceeded", fails=True, trap=loop, extra=("--deadline", "1"))
    print("[PASS] project discovery, overlays, typed check reports and trap deadlines")

    source.unlink()
    invoke(failure="cannot read compiler entry")
    assert output.read_bytes() == expected
    print("[PASS] standalone Wasm compiler, entry import, close and last successful build")

    component = os.getenv("PEN_TEST_COMPONENT")
    if component:
        config = {"wasm": str(Path(component).resolve()), "timeout": 3}
        for program, failure in [(None, "pen.json lets this plugin run no program named squidc"), ("/bin/false", "closed its output")]:
            if program:
                config["run"] = {"squidc": program}
            manifest.write_text(json.dumps({
                "compiler": {"plugin": "demo"}, "plugins": {"demo": config},
            }))
            invoke(failure=failure)
            assert output.read_bytes() == expected
        stalled = project / "stalled"
        stalled.write_text("#!/bin/sh\nexec sleep 30\n")
        stalled.chmod(0o755)
        config.update({"timeout": 1, "run": {"squidc": str(stalled)}})
        manifest.write_text(json.dumps({
            "compiler": {"plugin": "demo"}, "plugins": {"demo": config},
        }))
        invoke(failure="compiler call exceeded")
        assert output.read_bytes() == expected
        print("[PASS] Squid compiler grant denial, early process exit and stalled child")


def check_checkout_tool(pen, tmp):
    """The checkout owns the program. Pen selects it and forwards the streams."""
    root = Path(tmp) / "library with tools"
    source = root / "tool project/src"
    source.mkdir(parents=True)
    (source.parent / "Cargo.toml").write_text(
        '[package]\nname = "echo-test"\nversion = "0.1.0"\nedition = "2021"\n'
    )
    (source / "main.rs").write_text(r'''
fn main() {
    let args: Vec<_> = std::env::args().skip(1).collect();
    if args.is_empty() { std::process::exit(7); }
    let project = std::env::current_dir().unwrap();
    assert_eq!(project.as_os_str(), std::env::var_os("PEN_PROJECT").unwrap());
    assert!(project.join("pen.json").is_file());
    let mut line = String::new();
    std::io::stdin().read_line(&mut line).unwrap();
    println!("{} {}", args.join("|"), line.trim_end());
    let status = std::process::Command::new(std::env::var_os("PEN_EXECUTABLE").unwrap())
        .arg("--version").status().unwrap();
    assert!(status.success());
}
''')
    subprocess.run(["cargo", "generate-lockfile", "--offline"], cwd=source, check=True)
    manifest = root / "pen.json"
    config = {"tools": {"echo": {"manifest": "tool project/Cargo.toml", "bin": "echo-test"}}}
    manifest.write_text(json.dumps(config))

    def tool(*args):
        env = dict(os.environ, CARGO_TARGET_DIR=str(root / ".pen/target"), CARGO_NET_OFFLINE="true")
        return subprocess.run([pen, "tool", *args], cwd=source, env=env, input="with input\n",
                              text=True, capture_output=True, timeout=60)

    args = ["a b", "à", "", "--help", "--project", "$(false)"]
    ran = tool("echo", "--", *args)
    assert ran.returncode == 0 and ran.stdout.startswith("|".join(args) + " with input\npen-goose "), ran
    assert tool("echo", "--project", root).returncode == 1
    assert "no tool other" in tool("other").stderr
    unknown = tool("echo", "--unexpected")
    assert unknown.returncode == 1 and "pen tool has no option --unexpected" in unknown.stderr, unknown
    alias = root / "outside"
    alias.symlink_to(Path(tmp), target_is_directory=True)
    (Path(tmp) / "other.toml").write_text("outside")
    config["tools"]["echo"]["manifest"] = "outside/other.toml"
    manifest.write_text(json.dumps(config))
    assert "inside the checkout" in tool("echo").stderr
    print("[PASS] library tool from nested cwd, arguments, stdin, Pen callback, status and manifest boundary")



def check_checkout_cache(pen, project, source):
    # The sample compiler returns the selected file. Rebuild the same path
    # with a different result, then exercise a damaged compiler artifact.
    original = source.read_bytes()
    cache = project.parent / "test cache"
    cache.mkdir(mode=0o700)
    env = dict(os.environ, XDG_CACHE_HOME=str(cache))
    env.pop("PEN_WTIME_AOT", None)
    cmd = [Path(pen).resolve(), "test-guest", "--jobs", "1", "--filter", "spec_trial", source.name]

    def run(status=0, **options):
        result = subprocess.run(cmd, cwd=source.parent, text=True, capture_output=True,
                                timeout=30, env={**env, **options})
        assert result.returncode == status and ("FAIL " if status else "PASS ") + "spec_trial" in result.stderr, result

    def artifacts():
        return list(cache.rglob("library.so"))

    try:
        # Small tests and explicitly interpreted runs need no compiler cache.
        run()
        module = original + section(0, b"\x04bulk" + bytes(128 * 1024))
        source.write_bytes(module)
        run(PEN_WTIME_AOT="0")
        assert not artifacts()
        run()
        library, = artifacts()
        before = library.stat()
        image = library.read_bytes()
        run()
        assert library.stat().st_mtime_ns == before.st_mtime_ns
        broken = cache / "incomplete"
        broken.write_bytes(b"partial library")
        broken.replace(library)
        run()
        assert library.read_bytes() == image
        source.write_bytes(module.replace(struct.pack("<I", 0x42545354), b"bad!"))
        run(1)
        assert len(artifacts()) == 2
    finally:
        source.write_bytes(original)
    print("[PASS] targeted checkout worker, interpreter override, exact module reuse and cache repair")


def check_reference_suite(pen, project, manifest, config, source, modes):
    """The checkout's reference checks run only after a successful full guest suite."""
    native = project / "reference checks"
    native.mkdir()
    (native / "Cargo.toml").write_text(
        '[package]\nname = "reference-checks"\nversion = "1.0.0"\nedition = "2021"\n'
        '[lib]\npath = "suite.rs"\n[workspace]\n')
    (native / "suite.rs").write_text("""
#[test]
fn spec_trial() {
    let root = std::path::PathBuf::from(std::env::var_os("PEN_TEST_PROJECT").unwrap());
    assert_eq!(std::env::var("PEN_TEST_DEADLINE_SECONDS").unwrap(), "61");
    assert!(std::env::args().any(|arg| arg == "--test-threads=3"));
    let pen = std::env::var_os("PEN_EXECUTABLE").unwrap();
    assert!(std::process::Command::new(pen).arg("--version").status().unwrap().success());
    std::fs::write(root.join("ran"), "yes").unwrap();
}
#[test]
fn unselected() { panic!("missing filter") }
""")
    subprocess.run(["cargo", "generate-lockfile", "--offline"], cwd=native, check=True)
    config["tests"] = {"rust": ["reference checks/Cargo.toml"]}
    manifest.write_text(json.dumps(config))
    marker = project / "ran"
    def suite(mode, *files):
        return subprocess.run([Path(pen).resolve(), "test-guest", *mode, "--filter", "spec_trial",
                               "--jobs", "3", "--deadline", "61", *files],
                              cwd=source.parent, text=True, capture_output=True, timeout=60,
                              env={**os.environ, "CARGO_NET_OFFLINE": "true",
                                   "CARGO_TARGET_DIR": str(native / "target")})
    original = source.read_bytes()
    for mode in modes:
        result = suite(mode)
        assert result.returncode == 0 and marker.read_text() == "yes", result
        marker.unlink()
        result = suite(mode, source.name)
        assert result.returncode == 0 and not marker.exists(), result
        source.write_bytes(original.replace(struct.pack("<I", 0x42545354), b"bad!"))
        result = suite(mode)
        assert result.returncode == 1 and not marker.exists(), result
        source.write_bytes(original)
    (native / "external").symlink_to(project.parent, target_is_directory=True)
    (project.parent / "other.toml").write_text("outside")
    config["tests"]["rust"] = ["reference checks/external/other.toml"]
    manifest.write_text(json.dumps(config))
    result = suite(())
    assert result.returncode == 1 and "inside the checkout" in result.stderr, result
    del config["tests"]
    manifest.write_text(json.dumps(config))
    print("[PASS] full reference suite, filtered cases, explicit files, failed guests and manifest boundary")
