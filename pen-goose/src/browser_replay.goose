// The page supplies a URL fragment or downloaded bytes. Decode both
// here so the native and browser players agree on recording boundaries.
import std;
import os;
import protocol;
import recording;
import png;
import deflate;

const LINK_LIMIT: i64 = 256*1024*1024;
const REPLAY_DIGITS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

extern fn page_viewport(width: i32,height: i32) = "pen_viewport";
extern fn page_replay(dst: u8[:]) -> i32 = "pen_replay";
extern fn page_recording(path: const u8[:], bytes: const u8[:], fragment: const u8[:]) = "pen_recording";

fn unpack_fragment(text: const u8[:], raw: u8[>..]&) -> bool {
    var values: i64[256] = [-1;256];
    for digit,i in REPLAY_DIGITS { values[digit] = i; }
    var compressed: u8[>..] = [];
    var bits: i64 = 0;
    var word: i64 = 0;
    for digit in text {
        let v = values[digit];
        if v < 0 { return false; }
        word = ((word<<6) | v) & 65535;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            compressed.push(((word>>bits)&255) as u8);
        }
    }
    return inflate_raw(compressed,LINK_LIMIT,raw);
}

fn share_recording(path: const u8[:], raw: const u8[:]) {
    var compressed: u8[>..] = [];
    var fragment: u8[>..] = [];
    if raw.len <= LINK_LIMIT {
        deflate_fixed(raw,compressed);
        var word: i64 = 0;
        var bits: i64 = 0;
        for byte in compressed {
            word = ((word<<8) | (byte as i64)) & 65535;
            bits += 8;
            while bits >= 6 {
                bits -= 6;
                fragment.push(REPLAY_DIGITS[(word>>bits)&63]);
            }
        }
        if bits > 0 { fragment.push(REPLAY_DIGITS[(word<<(6-bits))&63]); }
    }
    page_recording(path,raw,fragment);
}

// Return the recorded viewport. Zero means the session can start live.
fn linked_recording(history: RecordingData&) -> i64,i64 {
    var bytes: u8[>..] = [];
    let size = page_replay(bytes) as i64;
    if size == 0 { return 0,0; }
    if abs(size) > LINK_LIMIT { write_stderr("replay exceeds 256 MiB\n"); return 0,0; }
    bytes.resize(abs(size),0);
    if page_replay(bytes) != size { return 0,0; }
    var unpacked: u8[>..] = [];
    if size < 0 && !unpack_fragment(bytes,unpacked) {
        write_stderr("could not unpack replay link\n");
        return 0,0;
    }
    var error: u8[>..] = [];
    let raw = if size < 0 { unpacked[..] } else { bytes[..] };
    if !rec_decode(raw,history,error) || history.frames.len == 0 {
        write_stderr(str("could not read replay: ",error,"\n"));
        return 0,0;
    }
    let at = history.frames[0].input_start;
    let width,w = whole_nonneg(history.inputs_pool[at+1]);
    let height,h = whole_nonneg(history.inputs_pool[at+2]);
    if !w || !h || width < 1 || height < 1 || width > 8192 || height > 8192 {
        write_stderr("invalid replay viewport\n");
        return 0,0;
    }
    return width,height;
}
