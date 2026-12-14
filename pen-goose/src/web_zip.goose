// Deterministic ZIP32 export. A streamed entry carries its CRC and lengths
// in a data descriptor so we can write the archive without seeking.
import std;
import binary;
import os;
import png;
import deflate;
import assets;
import launcher;
import staging;
import transfer;

root struct WebZip {
    target: u8[>..] = [],
    partial: u8[>..] = [],
    directory: u8[>..] = [],
    count: i64 = 0,
    total: i64 = 0,
    offset: i64 = 0,
}

fn zip_open(zip: WebZip&, source: const u8[:], site: const u8[:], path: const u8[:]) -> bool {
    if path.len == 0 { return true; }
    var dir: u8[>..] = [];
    var root: u8[>..] = [];
    let name = path[rfind(path,"/")+1..];
    if !destination_path(path_dir(path),dir) || !resolve_path(source,root) || name.len == 0 || name == "." || name == ".." {
        return staging_error("invalid ZIP destination");
    }
    path_join(dir,name,zip.target);
    if within_root(zip.target,site) || within_root(site,zip.target) || !build_subdir(root,zip.target) ||
       is_dir(zip.target) || !ensure_directory(dir) {
        return staging_error("write the ZIP outside the site and game sources");
    }
    path_join(dir,str(".pen-zip-",random_seed()),zip.partial);
    return !file_exists(zip.partial) && write_file_atomic(zip.partial,"");
}

fn zip_write(zip: WebZip&, bytes: const u8[:]) -> bool {
    if zip.offset+bytes.len >= 4294967295 { return staging_error("site exceeds ZIP32 limits"); }
    zip.offset += bytes.len;
    return append_file(zip.partial,bytes);
}

fn zip_fields(out: u8[>..]&, name: const u8[:], streamed: bool, method: u16, crc: u32, length: i64, size: i64) {
    binary::write_u16le(out,20);
    binary::write_u16le(out,if streamed { 0x0808 } else { 0x0800 });
    binary::write_u16le(out,method);
    binary::write_u16le(out,0);
    binary::write_u16le(out,0x21);
    binary::write_u32le(out,crc);
    binary::write_u32le(out,length as u32);
    binary::write_u32le(out,size as u32);
    binary::write_u16le(out,name.len as u16);
    binary::write_u16le(out,0);
}

fn zip_header(zip: WebZip&, name: const u8[:], streamed: bool, method: u16, crc: u32, length: i64, size: i64) -> bool {
    if name.len > 65535 || zip.count >= 65534 { return staging_error("too many files or path too long for ZIP"); }
    var bytes: u8[>..] = [];
    binary::write_u32le(bytes,0x04034b50);
    zip_fields(bytes,name,streamed,method,crc,length,size);
    bytes.append(name);
    return zip_write(zip,bytes);
}

fn zip_entry(zip: WebZip&, name: const u8[:], at: i64, streamed: bool, method: u16, crc: u32, length: i64, size: i64) -> bool {
    if size >= 4294967295 { return staging_error("file exceeds ZIP32 limits"); }
    if streamed {
        var desc: u8[>..] = [];
        binary::write_u32le(desc,0x08074b50);
        binary::write_u32le(desc,crc);
        binary::write_u32le(desc,length as u32);
        binary::write_u32le(desc,size as u32);
        if !zip_write(zip,desc) { return false; }
    }
    binary::write_u32le(zip.directory,0x02014b50);
    binary::write_u16le(zip.directory,0x0314);
    zip_fields(zip.directory,name,streamed,method,crc,length,size);

    // The directory has six bytes of comment length, disk and internal
    // attributes followed by four bytes of Unix mode and DOS flags.
    binary::write_u32le(zip.directory,0);
    binary::write_u16le(zip.directory,0);
    binary::write_u32le(zip.directory,0x81a40000);
    binary::write_u32le(zip.directory,at as u32);
    zip.directory.append(name);
    zip.count += 1;
    zip.total += size;
    if size > 200000000 || name.len > 240 {
        write_stderr(str("warning: itch.io would refuse this ZIP: ",name," exceeds the file or path limit\n"));
    }
    return true;
}

fn zip_file(zip: WebZip&, name: const u8[:], bytes: const u8[:]) -> bool {
    if zip.partial.len == 0 { return true; }
    let crc = crc32_update(0,bytes);
    var packed: u8[>..] = [];
    deflate_fixed(bytes,packed);
    return zip_encoded(zip,name,bytes,packed,crc);
}

fn zip_encoded(zip: WebZip&, name: const u8[:], bytes: const u8[:], packed: const u8[:], crc: u32) -> bool {
    if zip.partial.len == 0 { return true; }
    let at = zip.offset;
    let compress = packed.len > 0 && packed.len < bytes.len;
    let method: u16 = if compress { 8 } else { 0 };
    let data = if compress { packed } else { bytes };
    return zip_header(zip,name,false,method,crc,data.len,bytes.len) && zip_write(zip,data) &&
           zip_entry(zip,name,at,false,method,crc,data.len,bytes.len);
}

// Already compressed copies go into the archive verbatim.
fn zip_copy(zip: WebZip&, name: const u8[:], path: const u8[:], size: i64) -> bool {
    if zip.partial.len == 0 { return true; }
    let at = zip.offset;
    if !zip_header(zip,name,true,0,0,0,0) { return false; }
    var chunk: u8[>..] = [];
    var crc: u32 = 0;
    var offset: i64 = 0;
    while offset < size {
        if size <= 8388608 {
            if !read_file(path,chunk) || chunk.len != size { return false; }
        } else if !package_block(path,offset/PUSH_BLOCK,chunk) || chunk.len != min(PUSH_BLOCK,size-offset) {
            return false;
        }
        crc = crc32_update(crc,chunk);
        if !zip_write(zip,chunk) { return false; }
        offset += chunk.len;
    }
    return zip_entry(zip,name,at,true,0,crc,size,size);
}

fn zip_close(zip: WebZip&) -> bool {
    if zip.partial.len == 0 { return true; }
    if zip.count > 1000 || zip.total > 500000000 {
        write_stderr(str("warning: itch.io would refuse this ZIP: ",zip.count," files, ",zip.total," bytes\n"));
    }
    var end: u8[>..] = [];
    binary::write_u32le(end,0x06054b50);
    binary::write_u32le(end,0);
    binary::write_u16le(end,zip.count as u16);
    binary::write_u16le(end,zip.count as u16);
    binary::write_u32le(end,zip.directory.len as u32);
    binary::write_u32le(end,zip.offset as u32);
    binary::write_u16le(end,0);
    return zip_write(zip,zip.directory) && zip_write(zip,end);
}
