// PENPATCH v1 payloads stay zlib streams. Align the delta search windows
// to the same offsets in both versions, but refer to the full base file
// in every copy command. This keeps memory independent of package size.
import std;
import os;
import png;
import deflate;
import delta;
import sha256;
import package_manifest;

const PATCH_BLOCK: i64 = 4194304;

struct PackedFile {
    bits: DeflateBits = DeflateBits {},
    a: u32 = 1,
    b: u32 = 0,
    size: i64 = 0,
}

fn pack_block(dest: const u8[:], packed: PackedFile&, data: const u8[:], last: bool) -> bool {
    var bytes: u8[>..] = [];
    if packed.size == 0 {
        if !write_file(dest,"") { return false; }
        bytes.push(120);
        bytes.push(1);
    }
    adler_update(packed.a,packed.b,data);
    deflate_chunk(data,bytes,packed.bits,last);
    if last { png_put_be32(bytes,(packed.b<<16)|packed.a); }
    packed.size += bytes.len;
    return append_file(dest,bytes);
}

fn hash_matches(state: const Sha256State&, digest: const u8[:]) -> bool {
    var text: u8[>..] = [];
    let hash = sha256_result(state);
    append_sha256_hex(text,hash);
    return text[..] == digest[..];
}

fn version_block(path: const u8[:], file: const VersionEntry&, hash: Sha256State&, at: i64,
                 bytes: u8[>..]&) -> bool {
    bytes.clear();
    if at > file.size { return true; }
    let count = min(PATCH_BLOCK,file.size-at);
    let last = at+count == file.size;
    if read_file(path,at,count+(if last { 1 } else { 0 }),bytes) != count { return false; }
    if at == 0 || count > 0 { sha256_blocks(hash,bytes,last); }
    return true;
}

// Write both candidates incrementally. A failed digest check leaves
// only temporary data in the patch's private staging directory.
fn pack_changed(before: const PackageVersion&, old: i64, after: const PackageVersion&, i: i64,
                dest: const u8[:], candidate: const u8[:]) -> i64,bool {
    let source = entry_path(after,i);
    let file = after.files[i];
    let compare = old >= 0 && file.size >= 64;
    var parent: u8[>..] = [];
    if compare { parent.append(entry_path(before,old)); }
    var whole = PackedFile {};
    var diff = PackedFile {};
    var newer = Sha256State {};
    var older = Sha256State {};
    var bytes: u8[>..] = [];
    var base: u8[>..] = [];
    var changes: u8[>..] = [];
    var at: i64 = 0;
    loop {
        if !version_block(source,file,newer,at,bytes) { return -1,false; }
        let last = at+bytes.len == file.size;
        if !pack_block(dest,whole,bytes,last) { return -1,false; }
        if compare {
            if !version_block(parent,before.files[old],older,at,base) { return -1,false; }
            changes.clear();
            if base[..] == bytes[..] && bytes.len > 0 {
                changes.push(0);
                delta_number(changes,at);
                delta_number(changes,bytes.len);
            } else {
                delta_diff(base,bytes,at,changes);
            }
            if !pack_block(candidate,diff,changes,last) { return -1,false; }
        }
        at += PATCH_BLOCK;
        if last { break; }
    }
    if !hash_matches(newer,entry_text(after.pool,file.digest)) { return -1,false; }
    if compare {
        while at < before.files[old].size {
            if !version_block(parent,before.files[old],older,at,base) { return -1,false; }
            at += PATCH_BLOCK;
        }
        if !hash_matches(older,entry_text(before.pool,before.files[old].digest)) { return -1,false; }
        if diff.size < whole.size {
            if !rename_file(candidate,dest) { return -1,false; }
            return diff.size,true;
        }
        if !delete_file(candidate) { return -1,false; }
    }
    return whole.size,false;
}
