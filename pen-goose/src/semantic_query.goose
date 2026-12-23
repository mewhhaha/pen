// Application-defined observations on the developer console. Requests and
// replies are JSON code points. The frame extension itself carries bytes.
import std;
import json;
import json_parse;
import protocol;
import packets;
import semantic_data;
import semantic_history;
import semantic_pages;

fn sem_position(out: u8[>..]&, pos: i64) {
    if pos < 0 { out.append("null"); } else { format(out,"\"",pos,"\""); }
}

fn sem_status(h: const Observations&, reply: f32[>..]&) {
    var out: u8[>..] = [];
    out.append("{\"status\":\"ok\",\"tag\":");
    if h.tag != 0 { format(out,h.tag); } else { out.append("null"); }
    format(out,",\"epoch\":\"",h.epoch,"\",\"earliest\":");
    sem_position(out,if h.frames.len > 0 { h.frames[0].position } else { -1 });
    out.append(",\"latest\":");
    sem_position(out,if h.frames.len > 0 { h.frames[h.frames.len-1].position } else { -1 });
    format(out,",\"retained\":",h.frames.len,",\"retained_bytes\":",sem_retained(h),
           ",\"max_frames\":",SEM_FRAMES,",\"max_bytes\":",SEM_BYTES,
           ",\"evicted\":\"",h.evicted,"\",\"invalidated\":");
    let reason: const u8[:][5] = ["","capture_started","capture_disabled","schema_changed","build_changed"];
    if h.invalidated == 0 { out.append("null"); } else { json::format_string(out,reason[h.invalidated]); }
    out.append(",\"watch\":");
    if h.watch.len > 0 { out.append(h.watch); } else { out.append("null"); }
    out.append(",\"paused_at\":"); sem_position(out,h.paused_at);
    out.push('}');
    utf8_to_codepoints(out,reply);
}

fn sem_shape(req: json::Node?, op: const u8[:]) -> bool {
    if op == "status" || op == "unwatch" { return sem_keys(req,"op"); }
    if op == "capture" {
        let tag = json::member(req,"tag");
        return sem_keys(req,"op tag") && (sem_absent(tag) || sem_u32(tag) >= 0);
    }
    if op == "watch" {
        let rule = json::member(req,"watch");
        let field = json::member(rule,"field");
        return sem_keys(req,"op watch") && sem_keys(rule,"object field equals") &&
               (sem_absent(field) || sem_u32(field) >= 0) && !sem_absent(json::member(rule,"object"));
    }
    let first = json::member(req,"first");
    if !sem_absent(first) && sem_u32(first) < 0 { return false; }
    let obj = json::member(req,"object");
    if !sem_absent(obj) && !sem_identity(obj) { return false; }
    let _,position = json::as_string(json::member(req,"position"));
    if op == "seek" { return position && sem_keys(req,"op position"); }
    if op == "schema" || op == "objects" { return position && sem_keys(req,"op position first"); }
    if op == "values" { return position && !sem_absent(obj) && sem_keys(req,"op position first object"); }
    if op == "diff" || op == "decisions" {
        let diff = op == "diff";
        let _,a = json::as_string(json::member(req,if diff { "before" } else { "from" }));
        let _,b = json::as_string(json::member(req,if diff { "after" } else { "through" }));
        return a && b && sem_keys(req,if diff { "op before after object first" } else { "op from through object first" });
    }
    return false;
}

fn sem_arm(h: Observations&, rule: json::Node?, reply: f32[>..]&) {
    let obj = json::member(rule,"object");
    let field = json::member(rule,"field");
    let value = json::member(rule,"equals");
    if h.tag == 0 { sem_error(reply,"capture_disabled",false); return; }
    var expected: u8[>..] = [];
    if !sem_identity(obj) || (!sem_absent(value) && (sem_absent(field) || !sem_value(value,expected))) {
        sem_error(reply,"invalid_watch",true); return;
    }
    h.watch.clear(); h.paused_at = -1;
    h.watch.append("{\"object\":"); sem_json(obj,h.watch);
    h.watch.append(",\"field\":"); sem_json(field,h.watch);
    h.watch.append(",\"equals\":");
    if expected.len == 0 { h.watch.append("null"); } else { h.watch.append(expected); }
    h.watch.push('}');
    sem_status(h,reply);
}

fn sem_query(h: Observations&, req: json::Node?, op: const u8[:], reply: f32[>..]&) {
    let only = json::member(req,"object");
    let diff = op == "diff";
    let events = op == "decisions";
    let a,ok = sem_tick(req,if events { "from" } else if diff { "before" } else { "position" });
    let b,valid = sem_tick(req,if events { "through" } else { "after" });
    if !ok || ((diff || events) && !valid) { sem_error(reply,"invalid_position",true); return; }
    var p = SemPage {first:max(0,sem_id(req,"first"))};
    var meta: u8[>..] = [];
    if events {
        if sem_decision_rows(h,a,b,only,p,meta,reply) { sem_page_end(p,meta,reply); }
        return;
    }
    let at = sem_observed(h,a,reply);
    if at < 0 { return; }
    var spec: json::Node[>..] = [];
    var labels: u8[>..] = [];
    let schema,_ = parse_json(h.schema,spec,labels);
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let sample,_ = parse_json(sem_payload(h,at),doc,decoded);
    if op == "schema" { sem_describe(schema,p,meta); }
    else if op == "objects" { sem_list(sample,h.frames[at].restored,p,meta); }
    else if op == "values" {
        let obj = sem_object(sample,only);
        if !obj {
            sem_error(reply,if sem_id(sample,"omitted_objects") > 0 { "objects_omitted" } else { "object_absent" },false);
            return;
        }
        sem_values(schema,sample,obj,p,meta);
    } else {
        let end = sem_observed(h,b,reply);
        if end < 0 { return; }
        var doc_b: json::Node[>..] = [];
        var decoded_b: u8[>..] = [];
        let after,_ = parse_json(sem_payload(h,end),doc_b,decoded_b);
        format(meta,"{\"before\":\"",a,"\",\"after\":\"",b,"\",\"omitted_before\":",sem_id(sample,"omitted_objects"),
               ",\"omitted_after\":",sem_id(after,"omitted_objects"),",\"restored\":",h.frames[end].restored);
        sem_diff(schema,sample,after,only,p);
    }
    sem_page_end(p,meta,reply);
}

// Only the session controller can commit a seek.
fn semantic_answer(h: Observations&, data: const f32[:], reply: f32[>..]&, earliest: i64, latest: i64) -> i64 {
    var raw: u8[>..] = [];
    for lane in data {
        let cp,valid = whole_nonneg(lane);
        if !valid || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff) || raw.len >= 4096 {
            sem_error(reply,"invalid_semantic_request",true); return -1;
        }
        push_utf8(raw,cp);
    }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let req,_ = parse_json(raw,doc,decoded);
    let op = sem_text(req,"op");
    if raw.len > 4096 || !sem_shape(req,op) { sem_error(reply,"invalid_semantic_request",true); return -1; }
    if op == "capture" {
        let tag = sem_id(req,"tag");
        if tag == 0 || tag > MAX_EXTENSION_TAG { sem_error(reply,"invalid_extension_tag",true); return -1; }
        if max(0,tag) != h.tag {
            sem_reset(h,if tag > 0 { SEM_STARTED } else { SEM_DISABLED });
            h.evicted = 0;
            h.tag = max(0,tag);
        }
        sem_status(h,reply);
    } else if op == "status" || op == "unwatch" {
        if op == "unwatch" { h.watch.clear(); h.paused_at = -1; }
        sem_status(h,reply);
    } else if op == "watch" { sem_arm(h,json::member(req,"watch"),reply); }
    else if op == "seek" {
        let pos,valid = sem_tick(req,"position");
        if !valid { sem_error(reply,"invalid_position",true); }
        else if earliest < 0 || pos < earliest as u64 || pos > latest as u64 {
            sem_error(reply,"outside_retained_history",false);
        } else { return pos as i64; }
    } else { sem_query(h,req,op,reply); }
    return -1;
}
