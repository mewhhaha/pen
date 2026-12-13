// Desktop transport. The AOT player owns game files, timing and simulation.
// The device process receives only pixel and sample data and returns input.
import os;
import binary;

const WINDOW_POLL: u32 = 1;
const WINDOW_SHOW: u32 = 2;
const WINDOW_OPUS: u32 = 3;
const MAX_OPUS_BYTES: i64 = 67108864;
const MAX_OPUS_FRAMES: i64 = 48000*300;
const WINDOW_CLOSE: u32 = 0xffffffff;
const WINDOW_EVENTS: i64 = 4096;
const WINDOW_SAMPLES: i64 = 48000 / 60;

fn read_exact(out: u8[>..]&, size: i64) -> bool {
    out.clear();
    while out.len < size {
        let before = out.len;
        if !read_stdin(out,size-before) || out.len == before { return false; }
    }
    return out.len == size;
}

fn send_word(word: u32) {
    var bytes: u8[>..] = [];
    binary::write_u32le(bytes,word);
    write_stdout(bytes);
    flush_stdout();
}
