// Shared by the Wasm CLI and the native Windows and macOS file service.
import std;
import os;
import sha256;

fn has_stamp(image: const u8[:], tag: const u8[:]) -> bool {
    if tag.len == 0 { return false; }
    // A linked image can exceed 180 MiB. Skip over runs that cannot
    // contain the tail byte rather than comparing at each offset.
    var step: i64[256] = [0;256];
    for i in 256 { step[i] = tag.len; }
    for i in tag.len-1 { step[tag[i] as i64] = tag.len-1-i; }
    var end = tag.len;
    while end <= image.len {
        let last = image[end-1];
        if last == tag[tag.len-1] && image[end-tag.len..end] == tag[..] { return true; }
        end += step[last as i64];
    }
    return false;
}

// A linked player may be larger than a single Goose allocation region.
// The bytes entering the manifest, archive or version store must be the
// same bytes that carried the matching player stamp.
fn copy_versioned(source: const u8[:], output: const u8[:], size: i64, archive: bool,
                  marker: const u8[:], digest: u8[>..]&) -> bool {
    if !archive && !write_file(output,"") { return false; }
    var state = Sha256State {};
    var chunk: u8[>..] = [];
    var edge: u8[>..] = [];
    var matched = marker.len == 0;
    var at: i64 = 0;
    while at < size {
        chunk.clear();
        let count = min(size-at,4194304);
        if read_file(source,at,count,chunk) != count { return false; }
        if !matched {
            // A stamp may span two consecutive blocks.
            edge.append(chunk[..min(marker.len-1,count)]);
            matched = has_stamp(edge,marker) || has_stamp(chunk,marker);
            edge.clear();
            edge.append(chunk[max(0,count-marker.len+1)..]);
        }
        at += count;
        if !archive { sha256_blocks(state,chunk,at==size); }
        if !append_file(output,chunk) { return false; }
    }
    chunk.clear();
    if !matched || read_file(source,size,1,chunk) != 0 { return false; }
    if !archive {
        if size == 0 { sha256_blocks(state,chunk,true); }
        let hash = sha256_result(state);
        append_sha256_hex(digest,hash);
    }
    return true;
}
