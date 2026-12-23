// The few process imports of emit.goose, the guest compiler that the CLI
// runs in a private worker directory.
import std;
import os;
import guest_memory;

fn tool_import(view: AddressSpace, name: const u8[:], s: u64[10]&) -> u8 {
    var text: u8[>..] = [];
    var data: u8[>..] = [];
    if name == "gs_os_arg_count" { s[0] = arg_count() as u64; }
    else if name == "gs_os_clock_ns" { s[0] = clock_ns() as u64; }
    else if name == "exit" { flush_stdout(); exit(s[0] as! i64); }
    else if name == "gs_os_arg" {
        arg(s[0] as! i64,text);
        if !append_slice(view,s[2],text) { return 2; }
    } else if name == "newline" || starts_with(name,"print_") {
        write_stderr("the guest compiler printed a number\n");
        return 1;
    } else {
        if !read_slice(view,s[0],s[2],text) { return 2; }
        if name == "write" { write_stdout(text); }
        else if name == "gs_os_write_stderr" { write_stderr(text); }
        else if name == "abort" { write_stderr(str(text," at line ",s[4],"\n")); return 1; }
        else if name == "gs_os_make_dir" { s[0] = flag(make_dir(text)); }
        else if name == "gs_os_read_file" || name == "gs_os_getenv" {
            let ok = if name == "gs_os_read_file" { read_file(text,data) } else { env(text,data) };
            if !append_slice(view,s[4],data) { return 2; }
            s[0] = flag(ok);
        } else if name == "gs_os_write_file" {
            if !read_slice(view,s[4],s[6],data) { return 2; }
            s[0] = flag(write_file(text,data));
        } else { write_stderr(str("unsupported process import ",name,"\n")); return 1; }
    }
    return 0;
}

export fn wt_import(ctx: u64, base: u64, bytes: u64, field: u64, n: i64, slot: u64[10]&, argc: i64) -> u8 {
    if n <= 0 || n > 64 || argc < 0 || argc > 5 { return 1; }
    var name: u8[64] = [0;64];
    wt_load(name[0],field,n);
    return tool_import(AddressSpace {ctx:ctx,base:base,length:bytes},name[..n],slot);
}

fn main() {}
