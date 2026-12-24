// Link the pinned wtime machine-code backends into Pen's portable host.
// The image is position independent. Every process import and every system
// request of the runtime goes through one external branch at its start.
import std;
import os;
import types.error;
import types.features;
import types.types;
import decode.module;
import decode.decoder;
import validate.validator;
import aot.pgo;
import aot.x64_asm;
import aot.x64_codegen;
import aot.x64_host;
import aot.a64_codegen;
import binary;
import library;

let IMPORT_CALL: u32 = 0x1000;

fn check(err: wtype::Error) {
    if wtype::err_is_ok(err) { return; }
    var msg: u8[>..] = [];
    wtype::format_error(msg,err);
    write_stderr(str("pen image: ",msg,"\n"));
    exit(1);
}

fn fail(message: const u8[:]) {
    write_stderr(str("pen image: ",message,"\n"));
    exit(1);
}

// Called by the C host as reserve(state, array, bytes). Restore the pinned
// guest registers, call goose.reserve and publish the grown memory length.
fn reserve_entry(a: waot::X64Asm&, reserve: i64) -> i64 {
    let over = waot::x64_new_label(a);
    let entry = waot::x64_new_label(a);
    let saved: u8[6] = [waot::RBX,waot::RBP,waot::R12,waot::R13,waot::R14,waot::R15];
    let pinned: u8[4] = [waot::R12,waot::R13,waot::R14,waot::R15];
    waot::x64_jmp(a,over);
    waot::x64_bind(a,entry);
    for r in saved { waot::x64_push(a,r); }
    waot::x64_push(a,waot::RDI);
    for r,i in pinned { waot::x64_mov_rm(a,true,r,waot::RDI,8*(i as i32)); }
    waot::x64_push(a,waot::RSI);
    waot::x64_push(a,waot::RDX);
    waot::x64_call(a,reserve);
    waot::x64_pop(a,waot::RAX);
    waot::x64_pop(a,waot::RDI);
    waot::x64_mov_mr(a,true,waot::RDI,8,waot::R13);
    for i in saved.len { waot::x64_pop(a,saved[saved.len-1-i]); }
    waot::x64_ret(a);
    waot::x64_bind(a,over);
    return entry;
}

fn compile_x64(m: const wdec::Module&, reserve: u32, image: u8[>..]&) -> wtype::Error {
    let prefix: u8[5] = [0xe9,0,0,0,0]; // replaced by the external branch
    var entry: i64 = -1;
    var index: u32 = 0;
    return waot::compile_x64_with_linker(m,false,false,"","",null,image,
        "","",false,false,false,null,[],2,null,false,prefix,null,false,false,false,true) {
        asm, module, imp, trap, init, functions =>
        if entry < 0 { entry = reserve_entry(asm,functions[reserve]); }
        let ty = module.subtypes[imp.type_idx];
        let stub = waot::x64_new_label(asm);
        waot::x64_bind(asm,stub);
        waot::x64_lea_disp(asm,waot::RDI,waot::RSP,8);
        waot::x64_sub_ri(asm,true,waot::RSP,40);
        let pinned: u8[4] = [waot::R12,waot::R13,waot::R14,waot::R15];
        for r,i in pinned { waot::x64_mov_mr(asm,true,waot::RSP,8*(i as i32),r); }
        waot::x64_lea_rip(asm,waot::RAX,0,entry);
        waot::x64_mov_mr(asm,true,waot::RSP,32,waot::RAX);
        waot::x64_mov_rr(asm,true,waot::RSI,waot::RSP);
        waot::x64_mov_ri32(asm,waot::RAX,IMPORT_CALL+index);
        waot::x64_syscall(asm);
        waot::x64_mov_rm(asm,true,waot::R13,waot::RSP,8);
        waot::x64_add_ri(asm,true,waot::RSP,40);
        waot::host_return(asm,ty.len1 as i32,ty.len2 != 0);
        index += 1;
        stub
    };
}

fn compile_arm(m: const wdec::Module&, reserve: u32, image: u8[>..]&) -> wtype::Error {
    let prefix: u32[1] = [0x14000000]; // replaced by the external branch
    var pgo = waot::Pgo {};
    let near = waot::compile_aarch64_elf(m,false,"","",pgo,image,false,false,false,prefix,false,null,false,reserve as i64);
    if near.kind != wtype::ErrorKind.ResourceLimit { return near; }
    // A function over 1 MiB outgrows the reach of a conditional branch.
    // Branch around an unconditional one instead.
    image.clear();
    return waot::compile_aarch64_elf(m,false,"","",pgo,image,false,false,false,prefix,false,null,false,reserve as i64,true);
}

fn main() {
    let argv = args();
    let guest = argv.len >= 5 && argv[1] == "--library";
    let first = if guest { 2 } else { 1 };
    if !guest && argv.len != 4 { fail("usage: image [--library] x86_64|aarch64 MODULE DIRECTORY [CPU]"); }
    let arch = argv[first];
    let input = argv[first+1];
    let dir = argv[first+2];
    var raw: u8[>..] = [];
    if !read_file(input,raw) { fail("cannot read the module"); }
    let features = wtype::features_all_phase3_core();
    let limits = wtype::limits_default();
    var m = wdec::Module {};
    check(wdec::decode_module(raw,features,limits,m));
    check(wval::validate_for_codegen(m,features,limits));
    if guest {
        check(write_library(m,arch,if argv.len > 5 { argv[5] } else { "" },dir));
        return;
    }
    var starts = false;
    var reserve: i64 = -1;
    for ex in m.exports {
        if ex.kind != wtype::ExternalKind.Func { continue; }
        let name = wdec::mod_slice(m,ex.name);
        if name == "_start" { starts = true; }
        if name == "goose.reserve" {
            let idx,_ = wdec::mod_func_type_idx(m,ex.index);
            let ty = m.subtypes[idx];
            if ty.len1 == 2 && ty.len2 == 1 && m.val_types[ty.start1].kind == wtype::ValKind.I64 &&
                m.val_types[ty.start1+1].kind == wtype::ValKind.I64 { reserve = ex.index as i64; }
        }
    }
    if !starts || reserve < 0 || m.memories.len != 1 || m.memories[0].index_type != wtype::IndexType.I64 {
        fail("expected a memory64 bundled-host program");
    }
    var head: u8[>..] = [];
    head.append("static const struct { const char *name; uint8_t length, count, narrow, result; } imports[] = {\n");
    for imp in m.imports {
        if imp.kind != wdec::ImportKindTag.Func { fail("only function imports are supported"); }
        let group = wdec::mod_slice(m,imp.module_span);
        let name = wdec::mod_slice(m,imp.name_span);
        let ty = m.subtypes[imp.type_idx];
        if (group != "goose" && group != "env") || ty.len1 > 5 || ty.len2 > 1 { fail(str("unsupported import ",name)); }
        for c in name { if c != '_' && !(c >= 'a' && c <= 'z') && !(c >= '0' && c <= '9') { fail("unsupported import name"); } }
        var narrow: u32 = 0;
        for i in ty.len1 {
            let k = m.val_types[ty.start1+i].kind;
            if k == wtype::ValKind.V128 { fail(str("unsupported import ",name)); }
            if k == wtype::ValKind.I32 || k == wtype::ValKind.F32 { narrow |= 1<<(i as u32); }
        }
        var result: u32 = 0;
        if ty.len2 != 0 {
            let k = m.val_types[ty.start2].kind;
            result = if k == wtype::ValKind.I32 || k == wtype::ValKind.F32 { 1 } else { 2 };
        }
        format(head,"    {\"",name,"\",",name.len,",",ty.len1,",",narrow,",",result,"},\n");
    }
    head.append("};\n");
    let arm = arch == "aarch64";
    if !arm && arch != "x86_64" { fail("unknown architecture"); }
    var image: u8[>..] = [];
    check(if arm { compile_arm(m,reserve as! u32,image) } else { compile_x64(m,reserve as! u32,image) });
    // Text and constants keep their page distance, so no address changes.
    if image.len < 4096 { fail("missing machine code"); }
    let offset = str("#define GUEST_ENTRY ",(binary::u64le(image,24)-0x401000) as i64,"\n");
    if !write_file(str(dir,"/guest.bin"),image[4096..]) || !write_file(str(dir,"/imports.h"),head) ||
        !write_file(str(dir,"/entry.h"),offset) { fail("cannot write the image"); }
}
