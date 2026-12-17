// Optional state inspection uses the selected game adapter. No section
// layout is assumed for opaque guest snapshots.
import std;
import binary;
import packets;
import guest;
import protocol;
import edits;
import reload;
import ink_restore;

struct StateWatch {
    key: i64 = -1,
    lane: i64 = 0,
    compare: i64 = 0,
    target: f32 = 0.0,
    observed: i64 = -1,
    paused: i64 = -1,
    initial: f32 = 0.0,
    current: f32 = -1.0,
    seen: bool = false,
    held: bool = false,
}

fn debug_snapshot(game: LiveGame&,out: f32[>..]&) -> bool {
    // A renderer rejection must reach the next simulation request.
    return game.adapter.ink && game.adapter.valid && game.sess.published &&
           session_state_lanes(game,OP_SNAPSHOT,out);
}

fn debug_section(sections: const SavedSection[:],key: i64) -> SavedSection {
    for s in sections { if s.key == key { return s; } }
    return SavedSection {-1,0,0,0,0};
}

fn watch_update(w: StateWatch&,position: i64,sections: const SavedSection[:],state: const f32[:]) -> bool {
    let section = debug_section(sections,w.key);
    w.observed = position;
    if section.len <= w.lane { w.current = -1.0; w.held = false; return false; }
    let lane = state[section.start+w.lane];
    w.current = lane;
    if !w.seen { w.seen = true; w.initial = lane; }
    let change = binary::bits_of_f32(w.initial) != binary::bits_of_f32(lane);
    let held = (w.compare == DEVTOOLS_COMPARE_EQUAL && lane == w.target) ||
               (w.compare == DEVTOOLS_COMPARE_UNEQUAL && lane != w.target) ||
               (w.compare == DEVTOOLS_COMPARE_ABOVE && lane > w.target) ||
               (w.compare == DEVTOOLS_COMPARE_BELOW && lane < w.target) ||
               (w.compare == DEVTOOLS_COMPARE_CHANGES && change);
    let pause = held && !w.held;
    w.held = held;
    if pause { w.paused = position; }
    return pause;
}

fn watch_request(w: StateWatch&,game: LiveGame&,position: i64,r: const f32[:],out: f32[>..]&) {
    if r[3] == -1.0 { w = StateWatch {}; return; }
    if r[3] != -2.0 {
        let key,k = whole_nonneg(r[3]);
        let lane,l = whole_nonneg(r[4]);
        let kind,c = whole_nonneg(r[5]);
        if !k || !l || !c { out[1] = SERVICE_STATUS_FAILED as f32; return; }
        var state: f32[>..] = [];
        var sections: SavedSection[>..] = [];
        if !debug_snapshot(game,state) || !saved_sections(game.adapter,state,sections) {
            out[1] = SERVICE_STATUS_UNAVAILABLE as f32; return;
        }
        w = StateWatch {key:key,lane:lane,compare:kind,target:r[6]};
        let _ = watch_update(w,position,sections,state);
        w.paused = -1;
    }
    if w.key >= 0 {
        out.push(w.key as f32); out.push(w.lane as f32); out.push(w.compare as f32);
        out.push(w.target); out.push(w.current); out.push(w.paused as f32);
    }
}

fn debug_diff(game: LiveGame&,before: const f32[:],out: f32[>..]&) -> bool {
    var now: f32[>..] = [];
    var old: SavedSection[>..] = [];
    var current: SavedSection[>..] = [];
    if !saved_sections(game.adapter,before,old) || !debug_snapshot(game,now) ||
       !saved_sections(game.adapter,now,current) { return false; }
    // Visit current keys first, then any removed sections, once per key.
    for i in current.len+old.len {
        let key = if i < current.len { current[i].key } else { old[i-current.len].key };
        if out.len+5 > MAX_SERVICE_DATA+4 { break; }
        var seen = false;
        for j in (out.len-4)/5 { if out[4+5*j] == key as f32 { seen = true; break; } }
        if seen { continue; }
        let a = debug_section(old,key);
        let b = debug_section(current,key);
        var count: i64 = 0;
        var first: i64 = -1;
        for j in max(a.len,b.len) {
            if j < a.len && j < b.len && binary::bits_of_f32(before[a.start+j]) == binary::bits_of_f32(now[b.start+j]) { continue; }
            if first < 0 { first = j; }
            count += 1;
        }
        out.push(key as f32); out.push(a.len as f32); out.push(b.len as f32);
        out.push(count as f32); out.push(first as f32);
    }
    return true;
}
