// A granted compiler may be distributed as a single gzip member.
// Only the explicit program path is used. Ignore the header filename.
import std;
import os;
import binary;
import png;
import sha256;
import launcher;

fn gzip_program(bytes: const u8[:], output: u8[>..]&) -> bool {
    if bytes.len < 18 || bytes[0] != 0x1f || bytes[1] != 0x8b || bytes[2] != 8 { return false; }
    let flags = bytes[3];
    if (flags & 0xe0) != 0 { return false; }
    let end = bytes.len-8;
    var at: i64 = 10;
    if (flags & 4) != 0 {
        if at+2 > end { return false; }
        at += 2+(binary::u16le(bytes,at) as i64);
    }
    for mask in [8,16] {
        if (flags & mask) != 0 {
            while at < end && bytes[at] != 0 { at += 1; }
            at += 1;
        }
    }
    if (flags & 2) != 0 {
        if at+2 > end || (crc32_update(0,bytes[..at]) & 65535) != binary::u16le(bytes,at) as u32 { return false; }
        at += 2;
    }
    let expected = binary::u32le(bytes,end+4) as i64;
    return at < end && inflate_raw(bytes[at..end],expected,output) && output.len == expected &&
           crc32_update(0,output) == binary::u32le(bytes,end);
}

// Reuse verified bytes across child processes of one invocation. The
// private staging directory is removed by the launcher on every exit.
fn unpack_program(exe: u8[>..]&, digest: u8[>..]&) -> bool {
    var work: u8[>..] = [];
    var absolute: u8[>..] = [];
    var data: u8[>..] = [];
    if !env("PEN_SHIP_WORK",work) || work.len == 0 || !resolve_path(exe,absolute) || !read_file(absolute,data) { return false; }
    let hash = sha256_bytes(data);
    append_sha256_hex(digest,hash);
    let path = str(work,"/program-",digest);
    if !file_exists(path) {
        var unpacked: u8[>..] = [];
        if !gzip_program(data,unpacked) || !write_file_atomic(path,unpacked) { return false; }
    }
    exe.clear();
    exe.append(path);
    return true;
}
