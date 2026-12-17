// Desktop transport. The AOT player owns game files, timing and simulation.
// Device messages carry pixels, audio, input and optional clipboard text and browser requests.
import os;
import binary;
import packets;

// A poll can hint how many samples elapse per steady tick in its high word.
// Poll replies carry the event count in the low 16 bits and the
// requested stereo frame count in the high 16. The presentation echoes
// the frame count above the opcode, including after an early input poll.
// An activated platform screen reader requests a snapshot with action -1.
// Other replies carry action, widget ID, value and console flag.
const WINDOW_ACCESS_ACTION: i64 = -2;
const WINDOW_ACCESS_TREE: u32 = 26;
const WINDOW_POLL: u32 = 1;
// Browser backing size, or two u32 dimensions before the next native poll.
const WINDOW_RESIZE: u32 = 23;
const WINDOW_SHOW: u32 = 2;
// Host-only display request. The device sees a normal picture with silence.
const WINDOW_PAUSED: u32 = 9;
// Submit the clean picture to the recorder before adding the overlay.
const WINDOW_MOVIE: u32 = 10;
// The negotiated sample count, or zero when no device opened.
const WINDOW_AUDIO: u32 = 11;
const WINDOW_RUMBLE: u32 = 12;
// Focus flag followed by the logical text rectangle as four f32 lanes.
const WINDOW_TEXT_FIELD: u32 = 13;
// Visibility of the system pointer after applying console capture.
const WINDOW_CURSOR: u32 = 22;
// Query and apply both answer with status, mode, then counted u32 triples.
// Apply takes one (mode, width, height) request and returns no triples.
const WINDOW_DISPLAY_QUERY: u32 = 24;
const WINDOW_DISPLAY_APPLY: u32 = 25;

struct WindowChoice {
    mode: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
}

// A live GPU picture stays on the SDL device. Neither command replies:
// a guest worker may already be writing the next result on the same pipe.
const WINDOW_GPU_LOCAL: u32 = 14;
const WINDOW_SHOW_LOCAL: u32 = 15;
const WINDOW_URL: u32 = 16;
// Operation, numeric argument and counted f32 lanes. Replies carry status, value and counted UTF-8.
const WINDOW_STEAM: u32 = 17;
const WINDOW_STEAM_BIND: u32 = 18;
const WINDOW_WORKSHOP_POLL: u32 = 19;
const WORKSHOP_QUEUE_LIMIT: i64 = 64;
const WORKSHOP_SCENE_LIMIT: i64 = 96+MAX_STATE_FLOATS*4;
// Private device reply, never emitted as a service status.
const WORKSHOP_DEFERRED: i64 = SERVICE_STATUS_COUNT;
const WINDOW_URL_BYTES: i64 = 2048;
const WINDOW_OPUS: u32 = 3;
const WINDOW_COPY: u32 = 4;
const WINDOW_PASTE: u32 = 5;
const WINDOW_GPU: u32 = 6;
// Browser-only submissions of an already recorded developer overlay.
const WINDOW_OVERLAY_MORE: u32 = 20;
const WINDOW_OVERLAY_END: u32 = 21;
const WINDOW_OPUS_READ: u32 = 7;
const WINDOW_OPUS_RESET: u32 = 8;
const WINDOW_CLIPBOARD_FAILED: u32 = 0xffffffff;
const WINDOW_CLIPBOARD_BYTES: i64 = 4*MAX_SERVICE_DATA;
const MAX_OPUS_BYTES: i64 = 67108864;
const MAX_OPUS_FRAMES: i64 = 0xffffffff;
const STREAM_THRESHOLD: i64 = 48000*12;
const STREAM_WINDOW: i64 = 16384;
const STREAM_SLOTS: i64 = 8;
const WINDOW_CLOSE: u32 = 0xffffffff;
const WINDOW_EVENTS: i64 = 4096;
// SDL reserves these keys for the host. The session consumes them
// before passing the remaining input to tools, the game or a recording.
const WINDOW_SHORTCUT: i64 = -1;
const WINDOW_SAMPLES: i64 = 48000 / 60;

fn read_exact(out: u8[>..]&, size: i64) -> bool {
    out.clear();
    return read_until_size(out,size);
}

fn read_until_size(out: u8[>..]&, size: i64) -> bool {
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
