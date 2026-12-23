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

// Unit names depend on the module, so a rebuild in the same directory must
// not find the units of the last one. The first build has no directory yet.
fn clear_parts() -> bool {
    var names: u8[>..] = [];
    if !list_dir("code",names) { return true; }
    for name in split(names,'\n') {
        if ends_with(name,".c") && !delete_file(str("code/",name)) { return false; }
    }
    return true;
}

// List the generated translation units for the native compiler.
fn write_parts() -> bool {
    var names: u8[>..] = [];
    var parts: u8[>..] = [];
    if !list_dir("code",names) { return false; }
    for name in split(names,'\n') {
        if ends_with(name,".c") { parts.append(name); parts.push('\n'); }
    }
    return parts.len > 0 && write_file("code/parts",parts);
}

fn main() {
    if !clear_parts() { write_stderr("could not clear old guest translation units\n"); exit(1); }
    var raw:u8[>..]=[];
    if !read_file("game.wasm",raw) { write_stderr("cannot read staged game.wasm\n"); exit(1); }
    let features=wtype::features_all_phase3_core();
    let limits=wtype::limits_default();
    var m=wdec::Module {};
    var err=wdec::decode_module(raw,features,limits,m);
    if wtype::err_is_ok(err) { err=wval::validate_for_codegen(m,features,limits,false,false); }
    if wtype::err_is_ok(err) { err=waot::compile_c99(m,"code",false,false,clock_ns(),9223372036854775807,true,true,false); }
    if !wtype::err_is_ok(err) {
        var msg:u8[>..]=[];
        wtype::format_error(msg,err);
        write_stderr(str("wtime-aot: ",msg,"\n"));
        exit(1);
    }
    if !write_parts() { write_stderr("could not list guest translation units\n"); exit(1); }
}
