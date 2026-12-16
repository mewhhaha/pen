// Static exports reuse Pen's platform service worker. Its cache version
// covers the template and every sorted, length-prefixed site file.
import std;
import os;
import json;
import binary;
import sha256;
import globs;
import staging;
import asset_graph;
import transfer;
import web_zip;
import deflate;
import brotli;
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

// A gzip copy and a ZIP entry can share the same raw DEFLATE data.
// Only the gzip framing differs. Zero mtime keeps repeated exports stable.
const GZIP_HEADER: u8[10] = [31,139,8,0,0,0,0,0,0,255];

fn site_file(hash: SiteHash&, zip: WebZip&, site: const u8[:], name: const u8[:],
             bundle_size: i64, worker: u8[>..]&) -> bool {
    let path = str(site,"/",name);
    let stream = name == "game.tar" && bundle_size > 8388608;
    var bytes: u8[>..] = [];
    if !stream && !read_file(path,bytes) { return false; }
    let size = if stream { bundle_size } else { bytes.len };
    site_header(hash,name,size);
    if size < 1024 {
        worker.append("[]");
        site_hash(hash,bytes);
        return zip_file(zip,name,bytes);
    }
    let gzip = str(path,".gz");
    let brotli_path = str(path,".br");
    let archive = stream && zip.partial.len > 0;
    let at = zip.offset;
    if archive && !zip_header(zip,name,true,8,0,0,0) { return false; }
    if !write_file(gzip,GZIP_HEADER) || !write_file(brotli_path,"") { return false; }
    let start = zip.offset;
    var packed: u8[>..] = [];
    var bits = DeflateBits {};
    var br_bits = DeflateBits {};
    var crc: u32 = 0;
    var offset: i64 = 0;
    var gz_size: i64 = 18;
    var br_size: i64 = 0;
    while offset < size {
        if stream && (!package_block(path,offset/PUSH_BLOCK,bytes) || bytes.len != min(PUSH_BLOCK,size-offset)) {
            return staging_error("could not read game.tar chunk");
        }
        let first = offset == 0;
        offset += bytes.len;
        let final = offset == size;
        site_hash(hash,bytes);
        crc = crc32_update(crc,bytes);
        packed.clear();
        deflate_block(bytes,packed,bits,final);
        gz_size += packed.len;
        if !append_file(gzip,packed) { return false; }
        if archive && !zip_write(zip,packed) { return false; }
        if !stream && !zip_encoded(zip,name,bytes,packed,crc) { return false; }
        if final && gz_size*10 > size*9 { break; }
        packed.clear();
        brotli_block(bytes,packed,br_bits,first,final);
        br_size += packed.len;
        if !append_file(brotli_path,packed) { return false; }
    }
    if archive && !zip_entry(zip,name,at,true,8,crc,zip.offset-start,size) { return false; }
    if gz_size*10 > size*9 {
        worker.append("[]");
        return delete_file(gzip) && delete_file(brotli_path);
    }
    packed.clear();
    binary::write_u32le(packed,crc);
    binary::write_u32le(packed,size as! u32);
    if !append_file(gzip,packed) { return false; }
    if br_size*10 <= size*9 {
        worker.append("[\"br\",\"gz\"]");
        if !zip_copy(zip,str(name,".br"),brotli_path,br_size) { return false; }
    } else {
        worker.append("[\"gz\"]");
        if !delete_file(brotli_path) { return false; }
    }
    return zip_copy(zip,str(name,".gz"),gzip,gz_size);
}

fn prepare_site(site: const u8[:], size: i64, zip: WebZip&) -> bool {
    let source = embed_file("../../crates/pen-web/service-worker.js");
    let placeholder = "const EXPORT = null;";
    let at = find(source,placeholder);
    if at < 0 || at != rfind(source,placeholder) { return staging_error("invalid service worker template"); }
    var listing = AssetPaths {};
    var files = PathSet {};
    if !asset_files(site,listing) { return false; }
    for i in listing.keys.len {
        let name = asset_key(listing,i);
        if name != "service-worker.js" { add_path(files,name); }
    }
    sort_paths(files);
    var hash = SiteHash { state: Sha256State {} };
    site_hash(hash,source);
    var worker: u8[>..] = [];
    worker.append(source[..at]);
    worker.append("const EXPORT = {\"files\":{");
    for i in files.names.len {
        let name = file_key(files,i);
        if i > 0 { worker.push(','); }
        json::format_string(worker,name);
        worker.push(':');
        if !site_file(hash,zip,site,name,size,worker) { return staging_error(str("cannot export ",name)); }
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
