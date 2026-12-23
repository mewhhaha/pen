// Compile one already-staged core module to the same machine code as
// guest.py on Linux. Work only in a private worker directory.
import std;
import os;
import types.error;
import types.features;
import types.types;
import decode.module;
import decode.decoder;
import validate.validator;
import library;

fn main() {
    let argv = args();
    if argv.len < 2 { write_stderr("usage: wtime-emit x86_64|aarch64 [CPU]\n"); exit(2); }
    var raw:u8[>..]=[];
    if !read_file("game.wasm",raw) { write_stderr("cannot read staged game.wasm\n"); exit(1); }
    let features=wtype::features_all_phase3_core();
    let limits=wtype::limits_default();
    var m=wdec::Module {};
    var err=wdec::decode_module(raw,features,limits,m);
    if wtype::err_is_ok(err) { err=wval::validate_for_codegen(m,features,limits); }
    if wtype::err_is_ok(err) { err=write_library(m,argv[1],if argv.len > 2 { argv[2] } else { "" },"code"); }
    if !wtype::err_is_ok(err) {
        var msg:u8[>..]=[];
        wtype::format_error(msg,err);
        write_stderr(str("wtime-emit: ",msg,"\n"));
        exit(1);
    }
}
