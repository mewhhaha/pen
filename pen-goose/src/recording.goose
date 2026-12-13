// Binary .penrec input recording encoder/decoder (100% compatible with
// crates/pen-runtime/src/recording.rs) and deterministic rewind timeline.
import std;
import binary;
import protocol;
import text_util;
import packets;
import math_ext;

fn rec_put_u32(out: u8[>..]&, v: u32) {
    out.push((v & 0xff) as! u8);
    out.push(((v >> 8) & 0xff) as! u8);
    out.push(((v >> 16) & 0xff) as! u8);
    out.push(((v >> 24) & 0xff) as! u8);
}

fn rec_put_lanes(out: u8[>..]&, lanes: const f32[:]) {
    rec_put_u32(out, lanes.len as! u32);
    for v in lanes {
        rec_put_u32(out, binary::bits_of_f32(v));
    }
}

fn rec_encode_header(schema: i64, start_state: const f32[:], out: u8[>..]&) {
    out.clear();
    // "PENREC\0\0"
    out.append("PENREC");
    out.push(0);
    out.push(0);
    rec_put_u32(out, 1); // version 1
    rec_put_u32(out, schema as! u32);
    rec_put_lanes(out, start_state);
    rec_put_u32(out, 0); // scene count
    rec_put_u32(out, 0); // current scene + 1 (0 = none)
}

fn rec_append_frame(out: u8[>..]&, input_lanes: const f32[:], restored: bool) {
    rec_put_lanes(out, input_lanes);
    rec_put_u32(out, if restored { 1 } else { 0 });
    rec_put_u32(out, 0); // loads count
}

struct RecFrameSpan {
    input_start: i64,
    input_len: i64,
    restored: bool,
}

root struct RecordingData {
    schema: i64 = 0,
    start_state: f32[>..] = [],
    inputs_pool: f32[>..] = [],
    frames: RecFrameSpan[>..] = [],
}

fn rec_read_u32(bytes: const u8[:], pos: i64&) -> u32, bool {
    if pos + 4 > bytes.len { return 0, false; }
    let v = (bytes[pos] as u32) |
            ((bytes[pos + 1] as u32) << 8) |
            ((bytes[pos + 2] as u32) << 16) |
            ((bytes[pos + 3] as u32) << 24);
    pos += 4;
    return v, true;
}

fn rec_read_lanes(bytes: const u8[:], pos: i64&, max_n: i64, out: f32[>..]&) -> i64, bool {
    let cnt_u, ok = rec_read_u32(bytes, pos);
    if !ok { return 0, false; }
    let cnt = cnt_u as i64;
    if cnt < 0 || cnt > max_n || pos + cnt * 4 > bytes.len { return 0, false; }
    for _ in cnt {
        let bits, bok = rec_read_u32(bytes, pos);
        if !bok { return 0, false; }
        let f = binary::f32_of_bits(bits);
        if !is_finite_f32(f) { return 0, false; }
        out.push(f);
    }
    return cnt, true;
}

fn rec_decode(bytes: const u8[:], rec: RecordingData&, err_out: u8[>..]&) -> bool {
    rec.schema = 0;
    rec.start_state.clear();
    rec.inputs_pool.clear();
    rec.frames.clear();

    if bytes.len < 12 || !str_eq(bytes[0..6], "PENREC") || bytes[6] != 0 || bytes[7] != 0 {
        err_out.append("not a .penrec recording file");
        return false;
    }
    var pos: i64 = 8;
    let ver, okv = rec_read_u32(bytes, pos);
    if !okv || ver != 1 {
        err_out.append("unsupported .penrec version");
        return false;
    }
    let sc_u, oksc = rec_read_u32(bytes, pos);
    if !oksc || (sc_u as i64) < 1 || (sc_u as i64) > MAX_STATE_FLOATS {
        err_out.append("invalid recording schema");
        return false;
    }
    rec.schema = sc_u as i64;
    let _, okst = rec_read_lanes(bytes, pos, MAX_STATE_FLOATS, rec.start_state);
    if !okst {
        err_out.append("invalid recording initial state");
        return false;
    }
    let scene_cnt, okscn = rec_read_u32(bytes, pos);
    let _cur_scene, okcs = rec_read_u32(bytes, pos);
    if !okscn || !okcs {
        err_out.append("truncated recording scenes header");
        return false;
    }
    var skip_buf: f32[>..] = [];
    for _ in scene_cnt as i64 {
        skip_buf.clear();
        let _, oks = rec_read_lanes(bytes, pos, MAX_STATE_FLOATS, skip_buf);
        if !oks { err_out.append("truncated recording scene"); return false; }
    }

    while pos < bytes.len {
        let save_pos = pos;
        let in_start = rec.inputs_pool.len;
        let in_len, oki = rec_read_lanes(bytes, pos, FRAME_HEADER_FLOATS + EVENT_FLOATS * MAX_EVENTS, rec.inputs_pool);
        if !oki || in_len < FRAME_HEADER_FLOATS {
            // Cut-short trailing frame: stop cleanly as Pen does.
            rec.inputs_pool.resize(in_start, 0.0);
            let _ = save_pos;
            break;
        }
        let flags, okf = rec_read_u32(bytes, pos);
        let load_cnt, okl = rec_read_u32(bytes, pos);
        if !okf || !okl || flags > 1 {
            rec.inputs_pool.resize(in_start, 0.0);
            break;
        }
        var loads_ok = true;
        for _ in load_cnt as i64 {
            let _k, okk = rec_read_u32(bytes, pos);
            let _ls, okls = rec_read_u32(bytes, pos);
            skip_buf.clear();
            let _, okll = rec_read_lanes(bytes, pos, MAX_STATE_FLOATS, skip_buf);
            if !okk || !okls || !okll { loads_ok = false; break; }
        }
        if !loads_ok {
            rec.inputs_pool.resize(in_start, 0.0);
            break;
        }
        rec.frames.push(RecFrameSpan {
            input_start: in_start,
            input_len: in_len,
            restored: flags == 1,
        });
    }
    return true;
}

// Rewind timeline storing periodic state snapshots and frame inputs.
struct MomentEntry {
    frame_idx: i64,
    state_start: i64,
    state_len: i64,
}

root struct Timeline {
    states_pool: f32[>..] = [],
    moments: MomentEntry[>..] = [],
    inputs_pool: f32[>..] = [],
    frame_starts: i64[>..] = [],
    frame_lens: i64[>..] = [],
}

fn timeline_push_moment(tl: Timeline&, frame_idx: i64, state: const f32[:]) {
    let st = tl.states_pool.len;
    for v in state { tl.states_pool.push(v); }
    tl.moments.push(MomentEntry { frame_idx: frame_idx, state_start: st, state_len: state.len });
}

fn timeline_push_input(tl: Timeline&, input: const f32[:]) {
    let st = tl.inputs_pool.len;
    for v in input { tl.inputs_pool.push(v); }
    tl.frame_starts.push(st);
    tl.frame_lens.push(input.len);
}
