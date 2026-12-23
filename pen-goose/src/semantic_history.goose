// Semantic observations stay separate from the simulation checkpoint.
// A seek replaces matching positions and preserves future samples until
// the game branches. Retention charges the shared schema once.
import std;
import json;
import json_parse;
import protocol;
import semantic_data;

const SEM_BYTES: i64 = 2097152;
const SEM_FRAMES: i64 = 3600;
const SEM_STARTED: i64 = 1;
const SEM_DISABLED: i64 = 2;
const SEM_CHANGED: i64 = 3;
const SEM_REBUILT: i64 = 4;
const SEM_MISSING: i64 = 1;
const SEM_INVALID: i64 = 2;

struct Observation {
    position: i64,
    restored: bool,
    unavailable: i64,
    data: StrSpan,
}

root struct Observations {
    tag: i64 = 0,
    epoch: i64 = 0,
    evicted: i64 = 0,
    invalidated: i64 = 0,
    schema: u8[>..] = [],
    frames: Observation[>..] = [],
    pool: u8[>..] = [],
    live: i64 = 0,
    watch: u8[>..] = [],
    paused_at: i64 = -1,
}

fn sem_reset(h: Observations&, why: i64) {
    h.schema.clear(); h.frames.clear(); h.pool.clear();
    h.live = 0;
    h.watch.clear(); h.paused_at = -1;
    h.epoch += 1;
    h.invalidated = why;
}

fn sem_retained(h: const Observations&) -> i64 {
    return h.live+h.schema.len+h.frames.len*40;
}

fn sem_lower(h: const Observations&, position: i64) -> i64 {
    var lo: i64 = 0;
    var hi = h.frames.len;
    while lo < hi {
        let mid = (lo+hi)/2;
        if h.frames[mid].position < position { lo = mid+1; } else { hi = mid; }
    }
    return lo;
}

fn sem_trim(h: Observations&, keep: i64) {
    if keep == 0 { return; }
    for i in keep { h.live -= h.frames[i].data.len; }
    for i in h.frames.len-keep { h.frames[i] = h.frames[i+keep]; }
    for _ in keep { h.frames.pop(); }
    h.evicted += keep;
}

fn sem_branch(h: Observations&, position: i64) {
    while h.frames.len > 0 && h.frames[h.frames.len-1].position > position {
        h.live -= h.frames[h.frames.len-1].data.len;
        h.frames.pop();
    }
    h.paused_at = -1;
}

fn sem_payload(h: Observations&, at: i64) -> u8[:] {
    let span = h.frames[at].data;
    return h.pool[span.start..span.start+span.len];
}

fn sem_compact(h: Observations&) {
    if h.pool.len <= SEM_BYTES { return; }
    var bytes: u8[>..] = [];
    for i in h.frames.len {
        let start = bytes.len;
        bytes.append(sem_payload(h,i));
        h.frames[i].data.start = start;
    }
    h.pool.clear();
    h.pool.append(bytes);
}

fn sem_equal(a: json::Node?, b: json::Node?) -> bool {
    if !a || !b { return !a && !b; }
    var left: u8[>..] = [];
    var right: u8[>..] = [];
    if !sem_value(a,left) || !sem_value(b,right) { return false; }
    return left[..] == right[..];
}

fn sem_get(obj: json::Node?, key: i64) -> json::Node? {
    return json::member(sem_find(json::member(obj,"fields"),"id",key),"value");
}

fn sem_transition(h: Observations&, previous: i64, data: u8[:]) -> bool {
    var old_doc: json::Node[>..] = [];
    var new_doc: json::Node[>..] = [];
    var rule_doc: json::Node[>..] = [];
    var old_dec: u8[>..] = [];
    var new_dec: u8[>..] = [];
    var rule_dec: u8[>..] = [];
    let before,_ = parse_json(sem_payload(h,previous),old_doc,old_dec);
    let after,_ = parse_json(data,new_doc,new_dec);
    let rule,_ = parse_json(h.watch,rule_doc,rule_dec);
    let id = json::member(rule,"object");
    let a = sem_object(before,id);
    let b = sem_object(after,id);
    if (!a && sem_id(before,"omitted_objects") > 0) || (!b && sem_id(after,"omitted_objects") > 0) { return false; }
    let field = sem_id(rule,"field");
    if field >= 0 {
        let from = sem_get(a,field);
        let to = sem_get(b,field);
        let expected = json::member(rule,"equals");
        return !sem_equal(from,to) && (sem_absent(expected) || sem_equal(to,expected));
    }
    if sem_id(a,"tag") != sem_id(b,"tag") || sem_id(a,"type_id") != sem_id(b,"type_id") { return true; }
    let fields = json::member(a,"fields");
    guard fields else { return false; }
    var item .= fields.first;
    while item {
        if !sem_equal(json::member(item,"value"),sem_get(b,sem_id(item,"id"))) { return true; }
        item .= item.next;
    }
    return false;
}

fn sem_extract(tag: i64, p: const f32[:], lay: const PacketLayout&, schema: u8[>..]&, data: u8[>..]&) -> i64 {
    if lay.extensions_count == 0 { return SEM_MISSING; }
    var at = lay.extras_end+2;
    var found = false;
    while at < p.len {
        let width = p[at+1] as i64;
        if p[at] == tag as f32 {
            if found || !sem_decode(p[at+2..at+2+width],schema,data) { return SEM_INVALID; }
            found = true;
        }
        at += 2+width;
    }
    return if found { 0 } else { SEM_MISSING };
}

fn sem_record(h: Observations&, position: i64, p: const f32[:], lay: const PacketLayout&,
              restored: bool, watching: bool) -> bool {
    if h.tag == 0 || !lay.valid { return false; }
    var descriptor: u8[>..] = [];
    var bytes: u8[>..] = [];
    let why = sem_extract(h.tag,p,lay,descriptor,bytes);
    if why != 0 { bytes.clear(); }
    else {
        if h.schema.len != 0 && h.schema[..] != descriptor[..] { sem_reset(h,SEM_CHANGED); }
        if h.schema.len == 0 { h.schema.append(descriptor); }
    }
    let at = sem_lower(h,position);
    let stop = watching && !restored && why == 0 && h.watch.len != 0 && at > 0 &&
        h.frames[at-1].position == position-1 && h.frames[at-1].unavailable == 0 &&
        sem_transition(h,at-1,bytes);
    if stop { h.paused_at = position; h.watch.clear(); }
    let row = Observation {position,restored,why,StrSpan {h.pool.len,bytes.len}};
    if at < h.frames.len && h.frames[at].position == position { h.live -= h.frames[at].data.len; }
    else {
        h.frames.push(row);
        var end = h.frames.len-1;
        while end > at { h.frames[end] = h.frames[end-1]; end -= 1; }
    }
    h.frames[at] = row;
    h.pool.append(bytes);
    h.live += bytes.len;
    while h.frames.len > SEM_FRAMES || sem_retained(h) > SEM_BYTES {
        let last = h.frames[h.frames.len-1];
        if last.position > position {
            h.live -= last.data.len;
            h.frames.pop();
            h.evicted += 1;
        } else { sem_trim(h,1); }
    }
    sem_compact(h);
    return stop;
}
