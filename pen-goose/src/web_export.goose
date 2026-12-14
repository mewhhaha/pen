// Static exports reuse Pen's platform service worker. Its cache version
// covers the template and every sorted, length-prefixed site file.
import std;
import os;
import json;
import binary;
import sha256;
import globs;
import staging;
import transfer;
import web_zip;
import deflate;
import png;

root struct SiteHash {
    state: Sha256State,
    tail: u8[>..] = [],
}

fn site_hash(hash: SiteHash&, data: const u8[:]) {
    var start: i64 = 0;
    if hash.tail.len > 0 {
        start = min(64-hash.tail.len,data.len);
        hash.tail.append(data[..start]);
        if hash.tail.len < 64 { return; }
        sha256_blocks(hash.state,hash.tail,false);
        hash.tail.clear();
    }
    let end = start+(data.len-start)/64*64;
    if end > start { sha256_blocks(hash.state,data[start..end],false); }
    hash.tail.append(data[end..]);
}

fn site_header(hash: SiteHash&, name: const u8[:], size: i64) {
    var header: u8[>..] = [];
    header.append(name);
    header.push(0);
    binary::write_u64le(header,size as u64);
    site_hash(hash,header);
}

// Read the staged tar once. The AOT launcher provides ranged reads.
fn site_bundle(hash: SiteHash&, zip: WebZip&, path: const u8[:], size: i64) -> bool {
    let archive = zip.partial.len > 0;
    let at = zip.offset;
    if archive && !zip_header(zip,"game.tar",true,8,0,0,0) { return false; }
    let start = zip.offset;
    var chunk: u8[>..] = [];
    var packed: u8[>..] = [];
    var bits = DeflateBits {};
    var crc: u32 = 0;
    var offset: i64 = 0;
    while offset < size {
        if !package_block(path,offset/PUSH_BLOCK,chunk) || chunk.len != min(PUSH_BLOCK,size-offset) {
            return staging_error("could not read game.tar chunk");
        }
        offset += chunk.len;
        site_hash(hash,chunk);
        if archive {
            crc = crc32_update(crc,chunk);
            packed.clear();
            deflate_block(chunk,packed,bits,offset == size);
            if !zip_write(zip,packed) { return false; }
        }
    }
    return !archive || zip_entry(zip,"game.tar",at,true,8,crc,zip.offset-start,size);
}

fn prepare_site(site: const u8[:], size: i64, zip: WebZip&) -> bool {
    let source = embed_file("../../crates/pen-web/service-worker.js");
    let placeholder = "const EXPORT = null;";
    let at = find(source,placeholder);
    if at < 0 || at != rfind(source,placeholder) { return staging_error("invalid service worker template"); }
    var listing: u8[>..] = [];
    var files = PathSet {};
    if !list_dir(site,listing) { return false; }
    for name in split(listing,'\n') {
        if name.len > 0 && name != "service-worker.js" { add_path(files,name); }
    }
    sort_paths(files);
    var hash = SiteHash { state: Sha256State {} };
    site_hash(hash,source);
    var worker: u8[>..] = [];
    worker.append(source[..at]);
    worker.append("const EXPORT = {\"files\":{");
    var bytes: u8[>..] = [];
    for i in files.names.len {
        let name = file_key(files,i);
        let path = str(site,"/",name);
        if i > 0 { worker.push(','); }
        json::format_string(worker,name);
        worker.append(":[]");
        if name == "game.tar" && size > 8388608 {
            site_header(hash,name,size);
            if !site_bundle(hash,zip,path,size) { return false; }
        } else {
            bytes.clear();
            if !read_file(path,bytes) { return staging_error(str("cannot read ",name)); }
            site_header(hash,name,bytes.len);
            site_hash(hash,bytes);
            if !zip_file(zip,name,bytes) { return staging_error(str("cannot archive ",name)); }
        }
    }
    sha256_blocks(hash.state,hash.tail,true);
    let digest = sha256_result(hash.state);
    worker.append("},\"version\":\"");
    for i in 8 { append_hex_u8(worker,digest.bytes[i]); }
    worker.append("\"};");
    worker.append(source[at+placeholder.len..]);
    return write_file_atomic(str(site,"/service-worker.js"),worker) &&
           zip_file(zip,"service-worker.js",worker) && zip_close(zip);
}
