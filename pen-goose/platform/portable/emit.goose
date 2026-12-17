// Compile one already-staged core module with the same wtime C backend
// as Pen's Linux cross-builder. Work only in a private worker directory.
import std;
import os;
import types.error;
import types.features;
import types.types;
import decode.module;
import decode.decoder;
import validate.validator;
import aot.c_codegen;

const UNIT_SIZE: i64 = 2000000;

// Match the cross-builder's translation units. A function's declarations,
// body and wrappers stay together, even for an unusually large function.
fn split_c() -> bool {
    var code: u8[>..] = [];
    if !read_file("code/sc0.c",code) { return false; }
    var parts: i64[>..] = [];
    var start: i64 = 0;
    var include_at: i64 = -1;
    for ch,i in code {
        if i > 0 && code[i-1] != '\n' { continue; }
        if ch == '#' && starts_with(code[i..],"#include \"f") { include_at = i; continue; }
        if ch == 's' && (starts_with(code[i..],"static uint8_t body") ||
                         starts_with(code[i..],"static NOINLINE uint8_t body")) {
            parts.push(if include_at < 0 { i } else { include_at });
        }
        include_at = -1;
    }
    parts.push(code.len);
    var count: i64 = 0;
    var unit: u8[>..] = [];
    for end,i in parts {
        if start == end || (i+1 < parts.len && parts[i+1]-start <= UNIT_SIZE) { continue; }
        unit.clear();
        if start > 0 { unit.append("#include \"types.h\"\n"); }
        unit.append(code[start..end]);
        if !write_file(str("code/part",count,".c"),unit) { return false; }
        start = end;
        count += 1;
    }
    return count > 0 && write_file("code/parts",str(count));
}

fn main() {
    var raw:u8[>..]=[];
    if !read_file("game.wasm",raw) { write_stderr("cannot read staged game.wasm\n"); exit(1); }
    let features=wtype::features_all_phase3_core();
    let limits=wtype::limits_default();
    var m=wdec::Module {};
    var err=wdec::decode_module(raw,features,limits,m);
    if wtype::err_is_ok(err) { err=wval::validate_for_codegen(m,features,limits,false,false); }
    if wtype::err_is_ok(err) { err=waot::compile_c99(m,"code",false,false,false,false); }
    if !wtype::err_is_ok(err) {
        var msg:u8[>..]=[];
        wtype::format_error(msg,err);
        write_stderr(str("wtime-aot: ",msg,"\n"));
        exit(1);
    }
    if !split_c() { write_stderr("could not write guest translation units\n"); exit(1); }
}
