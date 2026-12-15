// Decode zlib and PENPATCH v1 copy/literal operations as separate streams.
// Neither compression blocks nor command boundaries need to coincide
// with file reads, and a single literal may span an entire large file.
import std;
import os;
import png;
import sha256;
import delta;
import package_manifest;
import patch_data;

root struct PatchBase {
    offset: i64 = 0,
    size: i64 = 0,
    bytes: u8[>..] = [],
    literal: i64 = 0,
    pending: u8[>..] = [],
}

struct PatchTarget {
    left: i64,
    hash: Sha256State = Sha256State {},
    data: u8[>..] = [],
}

fn check_base(base: PatchBase&, path: const u8[:], v: const PackageVersion&, index: i64) -> bool {
    let entry = v.files[index];
    base.size = entry.size;
    var state = Sha256State {};
    loop {
        if !version_block(path,entry,state,base.offset,base.bytes) { return false; }
        if base.offset+base.bytes.len == entry.size { break; }
        base.offset += PATCH_BLOCK;
    }
    return hash_matches(state,entry_text(v.pool,entry.digest));
}

fn patch_write(out: PatchTarget&, path: const u8[:], data: const u8[:]) -> bool {
    if data.len > out.left { return false; }
    var start: i64 = 0;
    while start < data.len {
        let n = min(PATCH_BLOCK-out.data.len,data.len-start);
        out.data.append(data[start..start+n]);
        start += n;
        if out.data.len == PATCH_BLOCK {
            if !append_file(path,out.data) { return false; }
            sha256_blocks(out.hash,out.data,false);
            out.data.clear();
        }
    }
    out.left -= data.len;
    return true;
}

fn patch_copy(out: PatchTarget&, path: const u8[:], base: PatchBase&, source: const u8[:],
              start: i64, size: i64) -> bool {
    if start < 0 || size > base.size-start || size > out.left { return false; }
    var pos = start;
    let end = start+size;
    while pos < end {
        if pos < base.offset || pos >= base.offset+base.bytes.len {
            base.offset = (pos/PATCH_BLOCK)*PATCH_BLOCK;
            let n = min(PATCH_BLOCK,base.size-base.offset);
            base.bytes.clear();
            if read_file(source,base.offset,n,base.bytes) != n { return false; }
        }
        let count = min(base.offset+base.bytes.len,end)-pos;
        if !patch_write(out,path,base.bytes[pos-base.offset..pos-base.offset+count]) { return false; }
        pos += count;
    }
    return true;
}

fn patch_delta(out: PatchTarget&, path: const u8[:], base: PatchBase&, source: const u8[:],
               bytes: const u8[:], last: bool) -> bool {
    base.pending.append(bytes);
    var at: i64 = 0;
    while at < base.pending.len {
        if base.literal > 0 {
            let count = min(base.literal,base.pending.len-at);
            if !patch_write(out,path,base.pending[at..at+count]) { return false; }
            base.literal -= count;
            at += count;
            continue;
        }
        // One tag and at most two nine-byte variable length integers.
        if !last && base.pending.len-at < 19 { break; }
        let op = base.pending[at];
        if op > 1 { return false; }
        at += 1;
        let pos = if op == 0 { delta_read(base.pending,at) } else { 0 };
        let count = delta_read(base.pending,at);
        if count < 0 || count > out.left { return false; }
        if op == 1 { base.literal = count; }
        else if !patch_copy(out,path,base,source,pos,count) { return false; }
    }
    for i in base.pending.len-at { base.pending[i] = base.pending[at+i]; }
    base.pending.resize(base.pending.len-at,0);
    return !last || (base.literal == 0 && base.pending.len == 0);
}

fn unpack_patch(patch: const u8[:], start: i64, length: i64, path: const u8[:], size: i64,
                expected: const u8[:], before: const PackageVersion&, index: i64) -> bool {
    if start < 0 || length < 6 || length > 0x7fffffffffffffff-start || size > 0x3fffffffffefffff { return false; }
    var base = PatchBase {};
    var source: u8[>..] = [];
    if index >= 0 {
        source.append(entry_path(before,index));
        if !check_base(base,source,before,index) { return false; }
    }
    var out = PatchTarget {left: size};
    if !write_file(path,"") { return false; }
    var input: u8[>..] = [];
    if read_file(patch,start,2,input) != 2 || !valid_zlib_header(input) { return false; }
    let limit = if index < 0 { size } else { 2*size+1048576 };
    let end = start+length-4;
    var offset = start+2;
    var stream = InflateStream {};
    var output: u8[>..] = [];
    var total: i64 = 0;
    var a: u32 = 1;
    var b: u32 = 0;
    input.clear();
    while !stream.done {
        if input.len == 0 || (offset+input.len < end && input.len-stream.reader.pos < 65541) {
            offset += stream.reader.pos;
            stream.reader.pos = 0;
            input.clear();
            let count = min(PATCH_BLOCK,end-offset);
            if count <= 0 || read_file(patch,offset,count,input) != count { return false; }
        }
        let last = offset+input.len == end;
        if !inflate_step(input,limit-total,output,stream,last,PATCH_BLOCK+32768) { return false; }
        if !stream.done && output.len < PATCH_BLOCK+32768 { continue; }
        let ready = if stream.done { output.len } else { PATCH_BLOCK };
        adler_update(a,b,output[..ready]);
        if index < 0 {
            if !patch_write(out,path,output[..ready]) { return false; }
        } else if !patch_delta(out,path,base,source,output[..ready],stream.done) { return false; }
        // RFC 1951 refers back at most 32 KiB. Keep that history and any
        // bytes beyond the flush boundary for the next group of symbols.
        total += ready;
        for i in output.len-ready { output[i] = output[i+ready]; }
        output.resize(output.len-ready,0);
    }
    input.clear();
    if out.left != 0 || read_file(patch,end,4,input) != 4 ||
       png_read_be32(input,0) != ((b<<16)|a) { return false; }
    sha256_blocks(out.hash,out.data,true);
    return hash_matches(out.hash,expected) && (out.data.len == 0 || append_file(path,out.data));
}
