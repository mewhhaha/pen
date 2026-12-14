// Linux codec adapter. Ownership of the compressed data is independent
// of the window's message buffer. Only copied bytes cross the device pipe.
import std;
import os;
import binary;
import window_wire;

extern "libc.so.6" {
    fn opus_alloc(n: u64) -> u64 = "malloc";
    fn opus_copy(dst: u64, src: const u8&, n: u64) -> u64 = "memmove";
    fn opus_release(ptr: u64) = "free";
}

extern "libopusfile.so.0" {
    fn op_open_memory(data: u64, len: u64, err: u64) -> u64;
    fn op_pcm_total(file: u64, link: i32) -> i64;
    fn op_link_count(file: u64) -> i32;
    fn op_channel_count(file: u64, link: i32) -> i32;
    fn op_pcm_seek(file: u64, frame: i64) -> i32;
    fn op_read_float_stereo(file: u64, pcm: f32&, size: i32) -> i32;
    fn op_free(file: u64);
}

struct OpusTrack {
    data: u64, size: u64, frames: i64,
}

struct OpusReader {
    track: i64 = -1,
    handle: u64 = 0,
    cursor: i64 = 0,
}

root struct OpusDevice {
    tracks: OpusTrack[>..] = [],
    readers: OpusReader[STREAM_SLOTS] = [OpusReader {}; STREAM_SLOTS],
    scratch: f32[>..] = [],
}

fn close_tracks(d: OpusDevice&) {
    for &r in d.readers {
        if r.handle != 0 { op_free(r.handle); }
        r = OpusReader {};
    }
    for track in d.tracks { opus_release(track.data); }
    d.tracks.clear();
}

fn opus_frames(file: u64, frames: i64, data: f32[>..]&) -> bool {
    data.resize(frames*2,0.0);
    var at: i64 = 0;
    while at < frames {
        let n = op_read_float_stereo(file,data[2*at],((frames-at)*2) as i32);
        if n <= 0 { return false; }
        at += n;
    }
    return true;
}

fn opus_reply(samples: const f32[:]) {
    send_word((samples.len/2) as u32);
    write_stdout(bytes_of(samples));
    flush_stdout();
}

fn decode_opus(d: OpusDevice&, data: const u8[:]) {
    let n = data.len as u64;
    let bytes = opus_alloc(n);
    if bytes == 0 { send_word(0); return; }
    let _ = opus_copy(bytes,data[0],n);
    let file = op_open_memory(bytes,n,0);
    if file == 0 { opus_release(bytes); send_word(0); return; }
    let frames = op_pcm_total(file,-1);
    if frames > STREAM_THRESHOLD && frames <= MAX_OPUS_FRAMES {
        let id = d.tracks.len;
        d.tracks.push(OpusTrack { bytes,n,frames });
        send_word(frames as u32);
        send_word(id as u32);
        var mono = true;
        for i in op_link_count(file) {
            if op_channel_count(file,i as i32) != 1 { mono = false; break; }
        }
        send_word(if mono { 1 } else { 2 });
    } else {
        if frames > 0 && frames <= STREAM_THRESHOLD && opus_frames(file,frames,d.scratch) {
            opus_reply(d.scratch);
        } else { send_word(0); }
    }
    op_free(file);
    if frames <= STREAM_THRESHOLD || frames > MAX_OPUS_FRAMES { opus_release(bytes); }
}

fn read_opus(d: OpusDevice&, request: const u8[:]) {
    let id = binary::u32le(request,0) as i64;
    let slot = binary::u32le(request,4) as i64;
    let position = binary::u32le(request,8) as i64;
    let count = binary::u32le(request,12) as i64;
    if id >= d.tracks.len || slot >= STREAM_SLOTS || count <= 0 || count > STREAM_WINDOW {
        send_word(0); return;
    }
    let t = d.tracks[id];
    if position+count > t.frames { send_word(0); return; }
    let r: OpusReader& = d.readers[slot];
    if r.track != id || r.handle == 0 {
        if r.handle != 0 { op_free(r.handle); }
        r.handle = op_open_memory(t.data,t.size,0);
        r.track = id;
        r.cursor = 0;
        if r.handle == 0 { send_word(0); return; }
    }
    if r.cursor != position {
        // Opus prediction and the decoder's output filters need history
        // after a seek. Decode a half second before a discontinuity. A
        // continuous reader never seeks between adjacent windows.
        let start = if position > 24000 { position-24000 } else { 0 };
        if (r.cursor != start && op_pcm_seek(r.handle,start) != 0) ||
           (position > start && !opus_frames(r.handle,position-start,d.scratch)) {
            r.cursor = -1; send_word(0); return;
        }
    }
    if !opus_frames(r.handle,count,d.scratch) { r.cursor = -1; send_word(0); return; }
    r.cursor = position+count;
    opus_reply(d.scratch);
}

fn opus_request(opus: OpusDevice&, kind: u32, bytes: u8[>..]&) -> bool {
    if kind == WINDOW_OPUS {
        if !read_exact(bytes,4) { return false; }
        let n = binary::u32le(bytes,0) as i64;
        if n <= 0 || n > MAX_OPUS_BYTES || !read_exact(bytes,n) { return false; }
        decode_opus(opus,bytes);
    } else if kind == WINDOW_OPUS_READ {
        if !read_exact(bytes,16) { return false; }
        read_opus(opus,bytes);
    } else if kind == WINDOW_OPUS_RESET {
        close_tracks(opus);
    } else { return false; }
    return true;
}

fn audio_loop() {
    var d = OpusDevice {};
    var bytes: u8[>..] = [];
    while read_exact(bytes,4) {
        let kind = binary::u32le(bytes,0);
        if kind == WINDOW_CLOSE || kind == 0 {
            close_tracks(d);
            send_word(0);
            return;
        }
        if !opus_request(d,kind,bytes) { break; }
    }
    close_tracks(d);
    exit(1);
}
