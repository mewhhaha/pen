// Directory listings for the AArch64 AOT host. Use the same sorted
// newline-delimited convention as the standard library on x86-64.
import std;
import binary;
import os;

fn main() {
    var dir: u8[>..] = [];
    if !env("PEN_FS_DIR",dir) || dir.len == 0 { exit(1); }
    var ticket: u8[>..] = [];
    var path: u8[>..] = [];
    var entries: u8[>..] = [];
    loop {
        ticket.clear();
        while ticket.len < 8 {
            if !read_stdin(ticket,8-ticket.len) { return; }
        }
        let id = binary::u64le(ticket,0);
        let request = str(dir,"/",id,".path");
        let response = str(dir,"/",id,".entries");
        path.clear();
        entries.clear();
        entries.push(0);
        if read_file(request,path) && list_dir(path,entries) { entries[0] = 1; }
        let _ = delete_file(request);
        if !write_file_atomic(response,entries) { exit(1); }
    }
}
