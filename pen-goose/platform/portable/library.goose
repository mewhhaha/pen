// Compile a game to wtime's Library Protocol without a C compiler. The
// result is the Linux library's own code with its system requests sent
// through one external branch. library.c wraps it for Windows and macOS.
import std;
import os;
import types.error;
import types.types;
import decode.module;
import aot.pgo;
import aot.cache;
import aot.x64_codegen;
import aot.a64_codegen;
import binary;

fn half(raw: const u8[:], at: i64) -> i64 { return (raw[at] as i64)|((raw[at+1] as i64)<<8); }
fn word(raw: const u8[:], at: i64) -> i64 { return half(raw,at)|(half(raw,at+2)<<16); }

fn library_error(text: const u8[:]) -> wtype::Error { return wtype::err_new(wtype::ErrorKind.Link,text); }

fn compile_library(m: const wdec::Module&, arch: const u8[:], cpu: const u8[:], out: u8[>..]&) -> wtype::Error {
    // The game runs on other machines, and the emitter may itself run on one.
    if cpu == "native" { return library_error("--cpu native is only for Linux games, choose an x86-64 level"); }
    if arch == "aarch64" {
        if cpu.len > 0 { return library_error("--cpu is only for x86-64 games"); }
        let prefix: u32[1] = [0x14000000]; // replaced by the external branch
        var pgo = waot::Pgo {};
        let near = waot::compile_aarch64_elf(m,true,"","",pgo,out,false,false,false,prefix);
        if near.kind != wtype::ErrorKind.ResourceLimit { return near; }
        out.clear();
        return waot::compile_aarch64_elf(m,true,"","",pgo,out,false,false,false,prefix,false,null,false,-1,true);
    }
    let isa = if cpu.len == 0 { 2 } else { waot::x64_profile(cpu) };
    if isa == 0 { return library_error("unsupported --cpu"); }
    let prefix: u8[5] = [0xe9,0,0,0,0];
    return waot::compile_x64_with_linker(m,true,false,"","",null,out,
        "","",false,false,false,null,[],isa,null,false,prefix) {
        asm, module, imp, trap, init, functions => -1 as i64
    };
}

// Lay out the read-only segments as the loader would. Library Protocol
// code keeps all of its state in mappings, never in the last segment.
fn write_library(m: const wdec::Module&, arch: const u8[:], cpu: const u8[:], dir: const u8[:]) -> wtype::Error {
    var elf: u8[>..] = [];
    let err = compile_library(m,arch,cpu,elf);
    if !wtype::err_is_ok(err) { return err; }
    var image: u8[>..] = [];
    var text: i64 = -1;
    var dynamic: i64 = -1;
    for i in half(elf,56) {
        let p = 64+56*i;
        let kind = word(elf,p);
        let from = word(elf,p+8);
        let at = word(elf,p+16);
        let size = word(elf,p+32);
        if kind == 2 { dynamic = from; }
        if kind != 1 || (word(elf,p+4) == 6 && at != 0) { continue; }
        if word(elf,p+4) == 5 { text = at; }
        if image.len < at+size { image.resize(at+size,0); }
        for b,k in elf[from..from+size] { image[at+k] = b; }
    }
    if text < 0 || dynamic < 0 { return library_error("missing library code"); }
    var symbols: i64 = -1;
    var names: i64 = -1;
    var hash: i64 = -1;
    while word(elf,dynamic) != 0 {
        let value = word(elf,dynamic+8);
        if elf[dynamic] == 6 { symbols = value; }
        if elf[dynamic] == 5 { names = value; }
        if elf[dynamic] == 4 { hash = value; }
        dynamic += 16;
    }
    if symbols < 0 || names < 0 || hash < 0 { return library_error("missing library symbols"); }
    var head = str("#define GUEST_LIBRARY\n#define GUEST_TEXT ",text,"\n");
    for i in 1..word(elf,hash+4) {
        let start = names+word(elf,symbols+24*i);
        var end = start;
        while elf[end] != 0 { end += 1; }
        let name = elf[start..end];
        if starts_with(name,"wtime_aot_") { format(head,"#define GUEST_",name," ",word(elf,symbols+24*i+8),"\n"); }
    }
    let _ = make_dir(dir);
    if !write_file(str(dir,"/guest.bin"),image) || !write_file(str(dir,"/entry.h"),head) ||
        !write_file(str(dir,"/library.c"),embed_file("library.c")) ||
        !write_file(str(dir,"/memory.h"),embed_file("memory.h")) ||
        !write_file(str(dir,"/process.S"),embed_file("process.S")) { return library_error("cannot write the library"); }
    return wtype::err_ok();
}
