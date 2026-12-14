// Appended to a build-local copy of stdlib/os.goose on AArch64.
// wtime-aot 0.10 can replace a file there, but has no atomic write import.
fn write_file_atomic(path: const u8[:], data: const u8[:]) -> bool {
    var parent: i64 = 0;
    for i in path.len { if path[i] == '/' { parent = i+1; } }
    let tmp = str(path[..parent],".pen-write-",clock_ns());
    if file_exists(tmp) || is_dir(tmp) { return false; }
    if write_file(tmp,data) && rename_file(tmp,path) { return true; }
    let _ = delete_file(tmp);
    return false;
}

// Only the AOT host resolves the directory. An absolute path also keeps
// listings relative to the calling process when a launcher changes cwd.
extern fn directory_path(path: const u8[:], out: u8[:]) -> i64 = "gs_os_realpath";

fn list_dir(path: const u8[:], out: u8[>..]&) -> bool {
    if !is_dir(path) { return false; }
    var dir: u8[>..] = [];
    if !env("PEN_FS_DIR",dir) || dir.len == 0 { return false; }
    var resolved: u8[4096] = [0;4096];
    let length = directory_path(path,resolved);
    if length <= 0 || length >= resolved.len { return false; }
    let id = clock_ns();
    let request = str(dir,"/",id,".path");
    let response = str(dir,"/",id,".entries");
    if !write_file(request,resolved[..length]) { return false; }
    var ticket: u8[8] = [0;8];
    for i in 8 { ticket[i] = ((id as u64) >> ((i*8) as u64)) as! u8; }
    if !write_file(str(dir,"/requests"),ticket) { let _ = delete_file(request); return false; }
    var data: u8[>..] = [];
    while !read_file(response,data) {
        if clock_ns()-id > 30000000000 { return false; }
        sleep_ms(1);
    }
    let _ = delete_file(response);
    if data.len == 0 || data[0] != 1 { return false; }
    out.append(data[1..]);
    return true;
}
