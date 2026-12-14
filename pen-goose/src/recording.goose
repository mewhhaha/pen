// Binary .penrec v1 input recordings and the rewind timeline share frame storage.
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
    // Wasm memory stores numeric lanes in the recording's little-endian order.
    out.append(bytes_of(lanes));
}

struct RecLoad {
    kind: u32,
    schema: u32,
    start: i64,
    len: i64,
}

struct RecFrameSpan {
    input_start: i64,
    input_len: i64,
    restored: bool,
    load_start: i64,
    load_count: i64,
}

root struct RecordingData {
    schema: i64 = 0,
    start_state: f32[>..] = [],
    scene_header: u8[>..] = [],
    inputs_pool: f32[>..] = [],
    frames: RecFrameSpan[>..] = [],
    load_states: f32[>..] = [],
    loads: RecLoad[>..] = [],
}

fn rec_encode(rec: const RecordingData&, out: u8[>..]&) {
    rec_encode_from(rec,0,rec.frames.len,rec.start_state,rec.scene_header,out);
}

fn rec_encode_from(rec: const RecordingData&, start: i64, end: i64, state: const f32[:],
                   edits: const u8[:], out: u8[>..]&) {
    out.clear();
    out.append("PENREC");
    out.push(0);
    out.push(0);
    rec_put_u32(out, 1);
    rec_put_u32(out, rec.schema as! u32);
    rec_put_lanes(out, state);
    if edits.len > 0 {
        out.append(edits);
    } else {
        rec_put_u32(out, 0);
        rec_put_u32(out, 0);
    }
    for frame in rec.frames[start..end] {
        rec_put_lanes(out, rec.inputs_pool[frame.input_start..frame.input_start + frame.input_len]);
        rec_put_u32(out, if frame.restored { 1 } else { 0 });
        rec_put_u32(out, frame.load_count as! u32);
        for i in frame.load_count {
            let item = rec.loads[frame.load_start + i];
            rec_put_u32(out, item.kind);
            rec_put_u32(out, item.schema);
            rec_put_lanes(out, rec.load_states[item.start..item.start + item.len]);
        }
    }
}

fn rec_push_frame(rec: RecordingData&, input: const f32[:]) {
    rec.frames.push(RecFrameSpan {
        input_start: rec.inputs_pool.len, input_len: input.len, restored: false,
        load_start: rec.loads.len, load_count: 0,
    });
    rec.inputs_pool.append(input);
}

fn rec_push_load(rec: RecordingData&, state: const f32[:], kind: u32) {
    rec.frames[rec.frames.len - 1].load_count += 1;
    rec.loads.push(RecLoad {
        kind: kind, schema: rec.schema as! u32, start: rec.load_states.len, len: state.len,
    });
    rec.load_states.append(state);
}

fn rec_truncate(rec: RecordingData&, target: i64) {
    if target >= rec.frames.len { return; }
    let cut = rec.frames[target];
    rec.frames.resize(target, cut);
    rec.inputs_pool.resize(cut.input_start, 0.0);
    if cut.load_start < rec.loads.len {
        let first = rec.loads[cut.load_start];
        rec.load_states.resize(first.start, 0.0);
        rec.loads.resize(cut.load_start, first);
    }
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
    if cnt > max_n { return -1, false; }
    if pos + cnt * 4 > bytes.len { return 0, false; }
    for _ in cnt {
        let bits, bok = rec_read_u32(bytes, pos);
        if !bok { return 0, false; }
        let f = binary::f32_of_bits(bits);
        if !is_finite_f32(f) { return -1, false; }
        out.push(f);
    }
    return cnt, true;
}

fn rec_decode(bytes: const u8[:], rec: RecordingData&, err_out: u8[>..]&) -> bool {
    rec.schema = 0;
    rec.start_state.clear();
    rec.inputs_pool.clear();
    rec.frames.clear();
    rec.scene_header.clear();
    rec.loads.clear();
    rec.load_states.clear();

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
    let scene_start = pos;
    let scene_cnt, okscn = rec_read_u32(bytes, pos);
    let _cur_scene, okcs = rec_read_u32(bytes, pos);
    if !okscn || !okcs {
        err_out.append("truncated recording scenes header");
        return false;
    }
    if scene_cnt > SCENE_HISTORY_LIMIT || _cur_scene > scene_cnt {
        err_out.append("invalid recording edit history");
        return false;
    }
    var skip_buf: f32[>..] = [];
    for _ in scene_cnt as i64 {
        skip_buf.clear();
        let _, oks = rec_read_lanes(bytes, pos, MAX_STATE_FLOATS, skip_buf);
        if !oks { err_out.append("truncated recording scene"); return false; }
    }

    rec.scene_header.append(bytes[scene_start..pos]);

    // A partial final frame is recoverable. A complete invalid frame is not.
    while pos < bytes.len {
        let in_start = rec.inputs_pool.len;
        let in_len, oki = rec_read_lanes(bytes, pos, FRAME_HEADER_FLOATS + EVENT_FLOATS * MAX_EVENTS, rec.inputs_pool);
        if !oki && in_len == 0 { break; }
        if in_len < FRAME_HEADER_FLOATS {
            err_out.append("invalid recording frame");
            return false;
        }
        let flags, okf = rec_read_u32(bytes, pos);
        if !okf { break; }
        if flags > 1 { err_out.append("unknown recording frame flags"); return false; }
        let load_cnt, okl = rec_read_u32(bytes, pos);
        if !okl { break; }
        let first = rec.loads.len;
        for _ in load_cnt as i64 {
            let kind, okk = rec_read_u32(bytes, pos);
            if !okk { break; }
            if kind > 1 { err_out.append("unknown recording load kind"); return false; }
            let sc, oks = rec_read_u32(bytes, pos);
            if !oks { break; }
            if sc == 0 || (sc as i64) > MAX_STATE_FLOATS { err_out.append("invalid load schema"); return false; }
            let start = rec.load_states.len;
            let n, valid = rec_read_lanes(bytes, pos, MAX_STATE_FLOATS, rec.load_states);
            if n < 0 { err_out.append("invalid recorded state"); return false; }
            if !valid { break; }
            rec.loads.push(RecLoad { kind: kind, schema: sc, start: start, len: n });
        }
        if rec.loads.len - first != (load_cnt as i64) { break; }
        rec.frames.push(RecFrameSpan {
            input_start: in_start, input_len: in_len, restored: flags == 1,
            load_start: first, load_count: rec.loads.len - first,
        });
    }
    return true;
}

// Rewind timeline storing periodic state snapshots and frame inputs.
struct MomentEntry {
    build: i64,
    frame_idx: i64,
    state_start: i64,
    state_len: i64,
    display_frame: u32,
    elapsed: f32,
    edits: StrSpan,
    revision: i64,
}

// Keep only the reachable editor branch, plus the redo suffix until
// the user actually records a new scene. This history is independent of
// the frame timeline. A save contains one game snapshot, a moment both.
const SCENE_HISTORY_LIMIT: i64 = 200;

root struct EditHistory {
    scenes: StrSpan[>..] = [],
    lanes: f32[>..] = [],
    step: i64 = -1,
    revision: i64 = 0,
}

fn edit_scene(edits: const EditHistory&, step: i64) -> const f32[:] {
    let span = edits.scenes[step];
    return edits.lanes[span.start..span.start+span.len];
}

fn record_scene(edits: EditHistory&, scene: const f32[:]) {
    if edits.step >= 0 && edit_scene(edits,edits.step) == scene { return; }
    let keep = edits.step+1;
    if keep < edits.scenes.len {
        edits.lanes.resize(edits.scenes[keep].start,0.0);
        edits.scenes.resize(keep,StrSpan {0,0});
    }
    if keep == SCENE_HISTORY_LIMIT {
        let drop = edits.scenes[0].len;
        if drop > 0 {
            for i in drop..edits.lanes.len { edits.lanes[i-drop] = edits.lanes[i]; }
            edits.lanes.resize(edits.lanes.len-drop,0.0);
        }
        for i in 1..keep {
            let item = edits.scenes[i];
            edits.scenes[i-1] = StrSpan {item.start-drop,item.len};
        }
        edits.scenes.pop();
    }
    edits.step = edits.scenes.len;
    edits.scenes.push(StrSpan {edits.lanes.len,scene.len});
    edits.lanes.append(scene);
    edits.revision += 1;
}

fn write_edits(edits: const EditHistory&, out: u8[>..]&) {
    rec_put_u32(out,edits.scenes.len as u32);
    rec_put_u32(out,(edits.step+1) as u32);
    for i in edits.scenes.len { rec_put_lanes(out,edit_scene(edits,i)); }
}

fn read_edits(edits: EditHistory&, bytes: const u8[:]) -> bool {
    edits.scenes.clear();
    edits.lanes.clear();
    edits.step = -1;
    edits.revision += 1;
    if bytes.len == 0 { return true; }
    var pos: i64 = 0;
    let count,ok = rec_read_u32(bytes,pos);
    let cursor,valid = rec_read_u32(bytes,pos);
    if !ok || !valid || count > SCENE_HISTORY_LIMIT || cursor > count { return false; }
    for i in count as i64 {
        let at = edits.lanes.len;
        let size,read = rec_read_lanes(bytes,pos,MAX_STATE_FLOATS,edits.lanes);
        if !read { return false; }
        edits.scenes.push(StrSpan {at,size});
    }
    edits.step = (cursor as i64)-1;
    return pos == bytes.len;
}

root struct Timeline {
    build: i64 = 0,
    states_pool: f32[>..] = [],
    moments: MomentEntry[>..] = [],
    histories: u8[>..] = [],
}

fn timeline_push_moment(tl: Timeline&, edits: const EditHistory&, frame_idx: i64, state: const f32[:],
                        display_frame: u32, elapsed: f32) {
    // Consecutive checkpoints usually share the same edit history.
    var span = StrSpan {tl.histories.len,0};
    if tl.moments.len > 0 && tl.moments[tl.moments.len-1].revision == edits.revision {
        span = tl.moments[tl.moments.len-1].edits;
    } else {
        write_edits(edits,tl.histories);
        span.len = tl.histories.len-span.start;
    }
    let st = tl.states_pool.len;
    tl.states_pool.append(state);
    tl.moments.push(MomentEntry { build: tl.build, frame_idx: frame_idx, state_start: st, state_len: state.len,
                                  display_frame: display_frame, elapsed: elapsed, edits: span, revision: edits.revision });
}

fn timeline_truncate(tl: Timeline&, count: i64) {
    if count >= tl.moments.len { return; }
    let cut = tl.moments[count];
    tl.states_pool.resize(cut.state_start, 0.0);
    tl.moments.resize(count, cut);
    var size: i64 = 0;
    if count > 0 {
        let last = tl.moments[count-1].edits;
        size = last.start+last.len;
    }
    tl.histories.resize(size,0);
}

// Timelines count game time. A pause adds no input, and recorded ticks
// can have different durations even within one session.
const HISTORY_SECONDS: f64 = 30.0;
const MAX_KEPT_FRAMES: i64 = 20000;

fn history_before(history: const RecordingData&, end: i64, seconds: f64) -> i64 {
    var at = end;
    var elapsed: f64 = 0.0;
    while at > 0 && end-at < MAX_KEPT_FRAMES && elapsed < seconds {
        at -= 1;
        elapsed += history.inputs_pool[history.frames[at].input_start];
    }
    return at;
}

// Retain the checkpoint at keep and its suffix, adjusting all pooled
// offsets. Recordings still need their complete input and load streams.
fn timeline_forget(tl: Timeline&,history: RecordingData&,keep: i64,cut: i64) {
    let m = tl.moments[keep];
    if cut > 0 {
        let dropped = if cut == history.frames.len { history.loads.len } else { history.frames[cut].load_start };
        if dropped > 0 {
            let lanes = if dropped == history.loads.len { history.load_states.len } else { history.loads[dropped].start };
            for i in history.load_states.len-lanes { history.load_states[i] = history.load_states[i+lanes]; }
            history.load_states.resize(history.load_states.len-lanes,0.0);
            for i in history.loads.len-dropped {
                history.loads[i] = history.loads[i+dropped];
                history.loads[i].start -= lanes;
            }
            history.loads.resize(history.loads.len-dropped,history.loads[0]);
        }
        let skip = if cut == history.frames.len { history.inputs_pool.len } else { history.frames[cut].input_start };
        for i in history.inputs_pool.len-skip { history.inputs_pool[i] = history.inputs_pool[i+skip]; }
        history.inputs_pool.resize(history.inputs_pool.len-skip,0.0);
        for i in history.frames.len-cut {
            history.frames[i] = history.frames[i+cut];
            history.frames[i].input_start -= skip;
            history.frames[i].load_start -= dropped;
        }
        history.frames.resize(history.frames.len-cut,history.frames[0]);
    }
    for i in tl.states_pool.len-m.state_start { tl.states_pool[i] = tl.states_pool[i+m.state_start]; }
    tl.states_pool.resize(tl.states_pool.len-m.state_start,0.0);
    for i in tl.histories.len-m.edits.start { tl.histories[i] = tl.histories[i+m.edits.start]; }
    tl.histories.resize(tl.histories.len-m.edits.start,0);
    for i in tl.moments.len-keep {
        tl.moments[i] = tl.moments[i+keep];
        tl.moments[i].frame_idx -= cut;
        tl.moments[i].state_start -= m.state_start;
        tl.moments[i].edits.start -= m.edits.start;
    }
    tl.moments.resize(tl.moments.len-keep,m);
}
