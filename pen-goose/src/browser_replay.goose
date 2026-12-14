// The page supplies a URL fragment or downloaded bytes. Decode both
// here so the native and browser players agree on recording boundaries.
import std;
import os;
import protocol;
import recording;
import guest;
import png;
import deflate;

const LINK_LIMIT: i64 = 256*1024*1024;
const REPLAY_DIGITS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

extern fn page_download(image: bool,path: const u8[:],data: const u8[:]) = "pen_download";
extern fn page_choose() = "pen_choose";
extern fn page_file_name(name: u8[:]) -> i32 = "pen_file_name";
extern fn page_file_kind() -> i32 = "pen_file_kind";
extern fn page_read_file(data: u8[:]) -> i32 = "pen_read_file";
extern fn page_viewport(width: i32,height: i32) = "pen_viewport";
extern fn page_recording(path: const u8[:], bytes: const u8[:], fragment: const u8[:]) = "pen_recording";
extern fn page_spectate_active() -> i32 = "pen_spectate_active";
extern fn page_spectate_poll(data: u8[:]) -> i32 = "pen_spectate_poll";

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

// Links may only start recordings. Saves come from a file the player
// selected or dropped and take effect at the next live frame boundary.
fn page_arrival(candidate: RecordingData&, schema: i64, imported: f32[>..]&, pending: bool&, name: u8[>..]&) -> i64,i64 {
    var upload: u8[>..] = [];
    let count = page_read_file(upload) as i64;
    if count <= 0 || count > LINK_LIMIT { return 0,0; }
    let kind = page_file_kind();
    upload.resize(count,0);
    if page_read_file(upload) != count { return 0,0; }
    if kind != 0 || (count >= 8 && upload[..6] == "PENREC") {
        return page_decode(upload,kind == 2,candidate);
    }
    var err: u8[>..] = [];
    var state: f32[>..] = [];
    let version,valid = decode_save_file(upload,state,err);
    if valid && version == schema {
        name.resize(4096,0);
        let n = page_file_name(name) as i64;
        name.resize(n,0);
        imported.clear();
        imported.append(state);
        pending = true;
    } else { write_stderr("invalid or incompatible save\n"); }
    return 0,0;
}

// Return the recorded viewport. Zero leaves the current session alone.
fn page_decode(bytes: const u8[:], fragment: bool,history: RecordingData&) -> i64,i64 {
    var unpacked: u8[>..] = [];
    if fragment && !unpack_fragment(bytes,unpacked) {
        write_stderr("could not unpack replay link\n");
        return 0,0;
    }
    let raw = if fragment { unpacked[..] } else { bytes };
    var error: u8[>..] = [];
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
