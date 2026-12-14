// Inspect the game's copied UI lanes and the matching clean RGBA frame.
// No console sprites participate in the measurements.
import std;
import os;
import math;
import json;
import packets;
import protocol;
import assets;
import math_ext;

struct AuditNode {
    id: i64, role: i64, parent: i64, start: i64, name: i64,
    spoken: bool, included: bool, interactive: bool, focusable: bool, focused: bool, modal: bool,
    x: f32, y: f32, w: f32, h: f32,
}

root struct UiAudit {
    file: u8[>..] = [],
    captured: bool = false,
    wanted: bool = false,
    previous: f32[>..] = [],
    written: u8[>..] = [],
    measures: f32[>..] = [],
    last_measures: f32[>..] = [],
    report: u8[>..] = [],
    count: i64 = 0,
    capped: bool = false,
    answer: f32[>..] = [],
}

fn audit_open(a: UiAudit&) -> bool {
    if !env("PEN_A11Y_AUDIT",a.file) || a.file.len == 0 { return true; }
    var empty: u8[>..] = [];
    if !ensure_directory(path_dir(a.file)) || !write_file(a.file,empty) {
        write_stderr(str("cannot write PEN_A11Y_AUDIT ",a.file,"\n"));
        return false;
    }
    return true;
}

fn audit_kind(kind: i64) -> const u8[:] {
    if kind == AUDIT_FINDING_FOCUS { return "focus"; }
    if kind == AUDIT_FINDING_CONTRAST { return "contrast"; }
    if kind == AUDIT_FINDING_SIZE { return "size"; }
    return "unnamed";
}

fn audit_find(a: UiAudit&,kind: i64,n: AuditNode,number: f32,msg: const u8[:]) {
    if a.file.len > 0 {
        format(a.report,audit_kind(kind),": ",msg,"\n");
        a.measures.push(number);
    }
    // Service replies carry only whole findings. The file remains complete.
    if a.capped { return; }
    var codes: f32[>..] = [];
    utf8_to_codepoints(msg,codes);
    if a.answer.len+4+codes.len > MAX_SERVICE_DATA { a.capped = true; return; }
    a.answer.push(kind as f32);
    a.answer.push(n.id as f32);
    a.answer.push(number);
    a.answer.push(codes.len as f32);
    a.answer.append(codes);
    a.count += 1;
}

fn audit_label(ui: const f32[:],n: AuditNode,out: u8[>..]&) {
    let digits = "0123456789abcdef";
    format(out,UI_ROLE_NAMES[n.role]," #0x");
    var shift: i64 = 20;
    while shift > 0 && (n.id >> shift) == 0 { shift -= 4; }
    while shift >= 0 { out.push(digits[(n.id >> shift)&15]); shift -= 4; }
    if n.name == 0 { return; }
    var name: u8[>..] = [];
    codepoints_to_utf8(ui[n.start..n.start+n.name],name);
    out.push(' ');
    json::format_string(out,name);
}

fn audit_nodes(ui: const f32[:],nodes: AuditNode[>..]&) {
    // Match the access tree's first visible occurrence of each ID. Parent
    // references are one-based indices into the original packet.
    var ids: i64[>..] = [];
    var capacity: i64 = 8;
    while capacity < 2*(ui.len/UI_NODE_FLOATS) && capacity < 2*MAX_UI_NODES { capacity *= 2; }
    ids.resize(capacity,-1);
    var at: i64 = 0;
    while at < ui.len {
        let id = ui[at+LANE_UI_NODE_ID] as! i64;
        var parent = (ui[at+LANE_UI_NODE_PARENT] as! i64)-1;
        if parent >= nodes.len { parent = -1; }
        var keep = ui[at+LANE_UI_NODE_HIDDEN] == 0.0 && (parent < 0 || nodes[parent].included);
        if keep {
            var slot = id & (capacity-1);
            while ids[slot] != -1 && ids[slot] != id { slot = (slot+1)&(capacity-1); }
            keep = ids[slot] == -1;
            ids[slot] = id;
        }
        let length = ui[at+LANE_UI_NODE_TEXT_LENGTH] as! i64;
        let name = ui[at+LANE_UI_NODE_NAME_LENGTH] as! i64;
        let description = ui[at+LANE_UI_NODE_DESCRIPTION_LENGTH] as! i64;
        let focusable = ui[at+LANE_UI_NODE_FOCUSABLE] != 0.0;
        nodes.push(AuditNode {
            id:id, role:ui[at+LANE_UI_NODE_ROLE] as! i64, parent:parent, start:at+UI_NODE_FLOATS, name:name,
            spoken:name != 0 || length > name+description, included:keep,
            interactive:focusable || ui[at+LANE_UI_NODE_ACTIONS] != 0.0, focusable:focusable,
            focused:ui[at+LANE_UI_NODE_FOCUSED] != 0.0, modal:ui[at+LANE_UI_NODE_MODAL] != 0.0,
            x:ui[at+LANE_UI_NODE_X], y:ui[at+LANE_UI_NODE_Y], w:ui[at+LANE_UI_NODE_WIDTH], h:ui[at+LANE_UI_NODE_HEIGHT],
        });
        at += UI_NODE_FLOATS+length;
    }
}

fn audit_control(role: i64) -> bool {
    return role == UI_ROLE_BUTTON || role == UI_ROLE_CHECKBOX || role == UI_ROLE_SWITCH ||
           role == UI_ROLE_SLIDER || role == UI_ROLE_SPINBUTTON || role == UI_ROLE_MENUITEM ||
           role == UI_ROLE_TAB || role == UI_ROLE_RADIO || role == UI_ROLE_TEXTBOX;
}

fn audit_text(role: i64) -> bool {
    return role == UI_ROLE_TEXT || role == UI_ROLE_HEADING || role == UI_ROLE_STATUS;
}

fn audit_structure(a: UiAudit&,ui: const f32[:],nodes: const AuditNode[:]) {
    var label: u8[>..] = [];
    for n in nodes {
        if !n.included { continue; }
        let silent = if audit_text(n.role) { !n.spoken } else {
            n.name == 0 && (n.interactive || audit_control(n.role) || n.role == UI_ROLE_DIALOG || n.role == UI_ROLE_IMAGE)
        };
        if silent {
            label.clear();
            audit_label(ui,n,label);
            audit_find(a,AUDIT_FINDING_UNNAMED,n,0.0,str(label," has no name: a screen reader says only \"",UI_ROLE_NAMES[n.role],"\""));
        }
    }
    var focus: i64[>..] = [];
    var holds: bool[>..] = [];
    holds.resize(nodes.len,false);
    for n,i in nodes {
        if !n.focused { continue; }
        if n.included { focus.push(i); }
        else {
            label.clear();
            audit_label(ui,n,label);
            audit_find(a,AUDIT_FINDING_FOCUS,n,0.0,str(label," has the focus but the tree leaves it out"));
        }
    }
    if focus.len > 1 {
        label.clear();
        format(label,focus.len," nodes have the focus at once: ");
        for idx,i in focus {
            if i != 0 { label.append(", "); }
            audit_label(ui,nodes[idx],label);
        }
        audit_find(a,AUDIT_FINDING_FOCUS,nodes[focus[1]],0.0,label);
    }
    // Propagate focusable descendants in reverse tree order.
    for j in nodes.len {
        let i = nodes.len-1-j;
        let n = nodes[i];
        if n.included && n.parent >= 0 && (n.focusable || holds[i]) { holds[n.parent] = true; }
    }
    for n,i in nodes {
        if !n.included || n.role != UI_ROLE_DIALOG || !n.modal { continue; }
        label.clear();
        audit_label(ui,n,label);
        if !holds[i] {
            audit_find(a,AUDIT_FINDING_FOCUS,n,0.0,str(label," is modal but holds nothing to focus: the keyboard is trapped in it"));
        }
        for idx in focus {
            var at = idx;
            while at > i { at = nodes[at].parent; }
            if at != i {
                var outside: u8[>..] = [];
                audit_label(ui,nodes[idx],outside);
                audit_find(a,AUDIT_FINDING_FOCUS,nodes[idx],0.0,str("the focus is on ",outside,", outside the open modal ",label));
                break;
            }
        }
    }
}

// Select a percentile without sorting every pixel. Three-way partitioning
// handles solid backgrounds in a single pass.
fn audit_select(values: f32[:],k: i64) -> f32 {
    var lo: i64 = 0;
    var hi = values.len;
    while hi-lo > 1 {
        let pivot = values[(lo+hi)/2];
        var left = lo;
        var right = hi;
        var i = lo;
        while i < right {
            let v = values[i];
            if v < pivot {
                values[i] = values[left]; values[left] = v;
                left += 1; i += 1;
            } else if v > pivot {
                right -= 1;
                values[i] = values[right]; values[right] = v;
            } else { i += 1; }
        }
        if k < left { hi = left; }
        else if k >= right { lo = right; }
        else { return pivot; }
    }
    return values[lo];
}

fn audit_clip(v: f32,limit: i64) -> i64 {
    if v <= 0.0 { return 0; }
    if v >= limit as f32 { return limit; }
    return v as! i64;
}

fn audit_contrast(n: AuditNode,pixels: const u8[:],w: i64,h: i64,lut: const f32[:],
                  edge: f32[>..]&,inside: f32[>..]&) -> f32 {
    let x0 = audit_clip(n.x,w);
    let x1 = audit_clip(n.x+n.w,w);
    let y0 = audit_clip(n.y,h);
    let y1 = audit_clip(n.y+n.h,h);
    if x1-x0 < 4 || y1-y0 < 4 { return 0.0; }
    edge.clear(); inside.clear();
    for y in y0..y1 {
        for x in x0..x1 {
            let at = (y*w+x)*4;
            let l: f32 = 0.2126*lut[pixels[at]]+0.7152*lut[pixels[at+1]]+0.0722*lut[pixels[at+2]];
            if x == x0 || y == y0 || x+1 == x1 || y+1 == y1 { edge.push(l); }
            else { inside.push(l); }
        }
    }
    let bg = audit_select(edge,edge.len/2);
    for i in inside.len {
        let v = inside[i];
        inside[i] = if v > bg { (v+0.05)/(bg+0.05) } else { (bg+0.05)/(v+0.05) };
    }
    return audit_select(inside,inside.len-1-inside.len/20);
}

fn audit_round(v: f64) -> i64 {
    let low = floor(v);
    let i = low as! i64;
    if v-low > 0.5 || (v-low == 0.5 && (i&1) == 1) { return i+1; }
    return i;
}

fn audit_bounds(a: UiAudit&,ui: const f32[:],nodes: const AuditNode[:],pixels: const u8[:],w: i64,h: i64) {
    var label: u8[>..] = [];
    if pixels.len > 0 {
        for n in nodes {
            if !n.included || !n.focusable || n.w <= 0.0 || n.h <= 0.0 { continue; }
            if n.x < 0.0 || n.y < 0.0 || n.x+n.w > w as f32 || n.y+n.h > h as f32 {
                label.clear();
                audit_label(ui,n,label);
                audit_find(a,AUDIT_FINDING_FOCUS,n,0.0,str(label," lies partly off the screen (at ",
                    audit_round(n.x),",",audit_round(n.y),", ",audit_round(n.w),"x",audit_round(n.h),
                    "): a keyboard user cannot see it focused"));
            }
        }
        var lut: f32[256] = [0.0;256];
        for i in 256 {
            let c: f32 = (i as f32)/255.0;
            lut[i] = if c <= 0.04045 { c/12.92 } else { pow_pure((c+0.055)/1.055,2.4) as f32 };
        }
        var edge: f32[>..] = [];
        var inside: f32[>..] = [];
        for n in nodes {
            if !n.included || !n.spoken || !(audit_text(n.role) || audit_control(n.role) || n.role == UI_ROLE_LISTITEM) { continue; }
            let ratio = audit_contrast(n,pixels,w,h,lut,edge,inside);
            let large = n.h >= 37.0;
            if ratio >= 1.15 && ratio < (if large { 3.0 } else { 4.5 }) {
                label.clear();
                audit_label(ui,n,label);
                let tenth = audit_round((ratio as f64)*10.0);
                audit_find(a,AUDIT_FINDING_CONTRAST,n,ratio,str(label,": its text's contrast is ",
                    tenth/10,".",tenth%10,":1, below ",if large { "3" } else { "4.5" },":1"));
            }
        }
    }
    for n in nodes {
        if !n.included || !n.interactive || n.w <= 0.0 || n.h <= 0.0 { continue; }
        let least = if n.w < n.h { n.w } else { n.h };
        if least < 24.0 {
            label.clear();
            audit_label(ui,n,label);
            audit_find(a,AUDIT_FINDING_SIZE,n,least,str(label," is ",audit_round(n.w),"x",audit_round(n.h),
                " pixels, smaller than 24x24"));
        }
    }
}

fn audit_read(a: UiAudit&,ui: const f32[:],pixels: const u8[:],w: i64,h: i64,frame: i64) {
    var nodes: AuditNode[>..] = [];
    audit_nodes(ui,nodes);
    a.report.clear(); a.answer.clear(); a.measures.clear();
    a.count = 0;
    a.capped = false;
    audit_structure(a,ui,nodes);
    audit_bounds(a,ui,nodes,pixels,w,h);
    a.previous.clear(); a.previous.append(ui);
    if pixels.len == 0 { return; }
    a.captured = true;
    if a.file.len == 0 { return; }
    if a.report.len == 0 { a.report.append("no findings\n"); }
    if a.written[..] == a.report[..] && a.last_measures[..] == a.measures[..] { return; }
    if !append_file(a.file,str("frame ",frame,"\n",a.report,"\n")) {
        write_stderr(str("PEN_A11Y_AUDIT: could not append to ",a.file,"\n"));
        a.file.clear();
        return;
    }
    a.written.clear(); a.written.append(a.report);
    a.last_measures.clear(); a.last_measures.append(a.measures);
}
