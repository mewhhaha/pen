// Semantic replies use Unicode text lanes. Pagination is by complete
// rows, bounded independently of the size of the producer's observations.
import std;
import json;
import json_parse;
import protocol;
import packets;
import semantic_data;
import semantic_history;

root struct SemPage {
    first: i64,
    count: i64 = 0,
    total: i64 = 0,
    full: bool = false,
    rows: u8[>..] = [],
    row: u8[>..] = [],
}

fn sem_add(p: SemPage&) {
    if p.total >= p.first && !p.full {
        if p.count == 64 || p.rows.len+p.row.len-p.count > 10000 { p.full = true; }
        else {
            if p.count > 0 { p.rows.push(','); }
            p.rows.append(p.row);
            p.count += 1;
        }
    }
    p.total += 1;
    p.row.clear();
}

fn sem_page_end(p: SemPage&, meta: u8[>..]&, reply: f32[>..]&) {
    meta.append(",\"status\":\"ok\",\"rows\":["); meta.append(p.rows);
    format(meta,"],\"total\":",p.total,",\"next\":");
    if p.first+p.count < p.total { format(meta,p.first+p.count); } else { meta.append("null"); }
    meta.push('}');
    utf8_to_codepoints(meta,reply);
}

fn sem_error(reply: f32[>..]&, reason: const u8[:], invalid: bool) {
    reply[1] = if invalid { SERVICE_STATUS_FAILED as f32 } else { SERVICE_STATUS_UNAVAILABLE as f32 };
    let status = if invalid { "failed" } else { "unavailable" };
    var message: u8[>..] = [];
    format(message,"{\"status\":\"",status,"\",\"reason\":");
    json::format_string(message,reason);
    message.push('}');
    utf8_to_codepoints(message,reply);
}

fn sem_observed(h: const Observations&, pos: u64, reply: f32[>..]&) -> i64 {
    if h.tag == 0 { sem_error(reply,"capture_disabled",false); return -1; }
    let at = sem_lower(h,(pos&0x7fffffffffffffff) as i64);
    if at >= h.frames.len || (h.frames[at].position as u64) != pos {
        sem_error(reply,"not_retained",false); return -1;
    }
    if h.frames[at].unavailable == SEM_MISSING { sem_error(reply,"instrumentation_disabled",false); return -1; }
    if h.frames[at].unavailable == SEM_INVALID { sem_error(reply,"invalid_observation",false); return -1; }
    return at;
}

fn sem_describe(schema: json::Node?, p: SemPage&, meta: u8[>..]&) {
    meta.append("{\"schema\":"); sem_json(json::member(schema,"id"),meta);
    let list = json::member(schema,"types");
    guard list else { return; }
    var ty .= list.first;
    while ty {
        let id = sem_id(ty,"id");
        let d = json::member(ty,"descriptor");
        let variants = json::member(d,"variants");
        guard variants else { return; }
        var variant .= variants.first;
        while variant {
            let tag = sem_id(variant,"tag");
            format(p.row,"{\"type\":",id,",\"label\":"); sem_json(json::member(ty,"label"),p.row);
            format(p.row,",\"version\":",sem_id(d,"version"),",\"tag\":",tag,",\"variant\":");
            sem_json(json::member(variant,"label"),p.row);
            p.row.append(",\"field\":null}"); sem_add(p);
            let fields = json::member(variant,"fields");
            guard fields else { return; }
            var field .= fields.first;
            while field {
                format(p.row,"{\"type\":",id,",\"tag\":",tag,",\"field\":");
                sem_json(field,p.row); p.row.push('}'); sem_add(p);
                field .= field.next;
            }
            variant .= variant.next;
        }
        ty .= ty.next;
    }
}

fn sem_list(sample: json::Node?, restored: bool, p: SemPage&, meta: u8[>..]&) {
    format(meta,"{\"tick\":\"",sem_text(sample,"tick"),"\",\"omitted\":",sem_id(sample,"omitted_objects"),
           ",\"restored\":",restored);
    let objects = json::member(sample,"objects");
    guard objects else { return; }
    var obj .= objects.first;
    while obj {
        p.row.append("{\"id\":"); sem_json(json::member(obj,"id"),p.row);
        format(p.row,",\"type\":",sem_id(obj,"type_id"),",\"tag\":",sem_id(obj,"tag"),"}");
        sem_add(p);
        obj .= obj.next;
    }
}

fn sem_values(schema: json::Node?, sample: json::Node?, obj: json::Node?, p: SemPage&, meta: u8[>..]&) {
    let v = sem_variant(schema,obj);
    format(meta,"{\"tick\":\"",sem_text(sample,"tick"),"\",\"object\":");
    sem_json(json::member(obj,"id"),meta);
    meta.append(",\"variant\":"); sem_json(json::member(v,"label"),meta);
    let fields = json::member(obj,"fields");
    guard fields else { return; }
    var item .= fields.first;
    while item {
        let f = sem_find(json::member(v,"fields"),"id",sem_id(item,"id"));
        p.row.append("{\"field\":"); sem_json(f,p.row);
        p.row.append(",\"value\":"); sem_json(json::member(item,"value"),p.row);
        p.row.push('}'); sem_add(p);
        item .= item.next;
    }
}

fn sem_decision_rows(h: Observations&, pos: u64, last: u64, only: json::Node?, p: SemPage&,
                     meta: u8[>..]&, reply: f32[>..]&) -> bool {
    if last < pos || last-pos >= 3600 { sem_error(reply,"invalid_range",true); return false; }
    var omitted: i64 = 0;
    for offset in ((last-pos) as i64)+1 {
        let at = sem_observed(h,pos+(offset as u64),reply);
        if at < 0 { return false; }
        var doc: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let sample,_ = parse_json(sem_payload(h,at),doc,decoded);
        let events = json::member(sample,"decisions");
        if !events || sem_absent(events) { sem_error(reply,"decisions_disabled",false); return false; }
        omitted += sem_id(sample,"omitted_decisions");
        var row .= events.first;
        var index: i64 = 0;
        while row {
            if sem_absent(only) || sem_compare(json::member(row,"object"),only) == 0 {
                format(p.row,"{\"position\":\"",h.frames[at].position,"\",\"index\":",index,",\"decision\":");
                sem_json(row,p.row); p.row.push('}'); sem_add(p);
            }
            index += 1;
            row .= row.next;
        }
    }
    format(meta,"{\"omitted\":\"",omitted,"\"");
    return true;
}

fn sem_next_object(sample: json::Node?, last: json::Node?) -> json::Node? {
    let objects = json::member(sample,"objects");
    guard objects else { return null; }
    var obj .= objects.first;
    var best: json::Node? = null;
    while obj {
        let id = json::member(obj,"id");
        if (!last || sem_compare(last,id) < 0) && (!best || sem_compare(id,best) < 0) { best .= id; }
        obj .= obj.next;
    }
    return best;
}

fn sem_field(schema: json::Node?, obj: json::Node?, key: i64) -> json::Node? {
    return sem_find(json::member(sem_variant(schema,obj),"fields"),"id",key);
}

fn sem_compare_object(schema: json::Node?, before: json::Node?, after: json::Node?, id: json::Node?, p: SemPage&) {
    let a = sem_object(before,id);
    let b = sem_object(after,id);
    if !a && !b { return; }
    var prefix: u8[>..] = [];
    prefix.append("{\"object\":"); sem_json(id,prefix);
    if !a || !b {
        p.row.append(prefix);
        p.row.append(",\"change\":\"");
        if !a { p.row.append(if sem_id(before,"omitted_objects") == 0 { "created" } else { "previously_unobserved" }); }
        else { p.row.append(if sem_id(after,"omitted_objects") == 0 { "destroyed" } else { "unobserved" }); }
        p.row.append("\"}"); sem_add(p);
        return;
    }
    if sem_id(a,"type_id") != sem_id(b,"type_id") || sem_id(a,"tag") != sem_id(b,"tag") {
        p.row.append(prefix);
        format(p.row,",\"change\":\"variant\",\"before\":[",sem_id(a,"type_id"),",",sem_id(a,"tag"),
               "],\"after\":[",sem_id(b,"type_id"),",",sem_id(b,"tag"),"]}");
        sem_add(p);
    }
    var key: i64 = -1;
    loop {
        let x = sem_id(sem_next(json::member(a,"fields"),"id",key),"id");
        let y = sem_id(sem_next(json::member(b,"fields"),"id",key),"id");
        if x < 0 && y < 0 { break; }
        key = if x < 0 || y < 0 { max(x,y) } else { min(x,y) };
        let old = sem_get(a,key);
        let next = sem_get(b,key);
        if sem_equal(old,next) { continue; }
        var label .= sem_field(schema,b,key);
        if !label { label .= sem_field(schema,a,key); }
        p.row.append(prefix);
        format(p.row,",\"change\":\"field\",\"field\":",key,",\"label\":");
        sem_json(json::member(label,"label"),p.row);
        p.row.append(",\"before\":"); sem_json(old,p.row);
        p.row.append(",\"after\":"); sem_json(next,p.row);
        p.row.push('}'); sem_add(p);
    }
}

fn sem_diff(schema: json::Node?, before: json::Node?, after: json::Node?, only: json::Node?, p: SemPage&) {
    if !sem_absent(only) { sem_compare_object(schema,before,after,only,p); return; }
    var x .= sem_next_object(before,null);
    var y .= sem_next_object(after,null);
    while x || y {
        if !x || (y && sem_compare(x,y) > 0) {
            sem_compare_object(schema,before,after,y,p);
            y .= sem_next_object(after,y);
        } else {
            sem_compare_object(schema,before,after,x,p);
            if y && sem_compare(x,y) == 0 { y .= sem_next_object(after,y); }
            x .= sem_next_object(before,x);
        }
    }
}
