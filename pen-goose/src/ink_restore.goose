// An optional section view and migration proposal for Ink persist v1.
// Never look for these markers in opaque game state.
import std;
import os;
import engine;
import browser_hooks;
import ink_saved;
import math_ext;
import packets;

struct SavedSection {
    key: i64,
    version: i64,
    width: i64,
    start: i64,
    len: i64,
}

struct SectionResult {
    key: i64,
    fate: i64,
    saved: i64,
    version: i64,
}

fn ink_number(v: f32) -> i64 {
    if !is_finite_f32(v) || v < 0.0 || v >= 4294967296.0 { return -1; }
    let n = v as! i64;
    return if (n as f32) == v { n } else { -1 };
}

fn saved_sections(a: const StateAdapter&, state: const f32[:], sections: SavedSection[>..]&) -> bool {
    sections.clear();
    if !a.valid || !a.ink || state.len < 3 || state[0] != 5678.0 { return false; }
    let count = ink_number(state[2]);
    if count < 0 || count > (state.len-3)/4 { return false; }
    var at: i64 = 3;
    for i in count {
        if at+4 > state.len { sections.clear(); return false; }
        let key = ink_number(state[at]);
        let version = ink_number(state[at+1]);
        let width = ink_number(state[at+2]);
        let length = ink_number(state[at+3]);
        at += 4;
        if key < 0 || version < 0 || width < 0 || length < 0 || at+length > state.len {
            sections.clear(); return false;
        }
        sections.push(SavedSection {key,version,width,at,length});
        at += length;
    }
    if at != state.len { sections.clear(); return false; }
    return true;
}

fn read_outcomes(a: const StateAdapter&, answer: const f32[:], results: SectionResult[>..]&) -> bool {
    results.clear();
    if !a.valid || !a.ink || answer.len < 2 || answer[0] != 5680.0 { return false; }
    let count = ink_number(answer[1]);
    if count < 0 || count*4+2 != answer.len { return false; }
    for i in count {
        let start = 2+4*i;
        let key = ink_number(answer[start]);
        let fate = ink_number(answer[start+1]);
        let saved = ink_number(answer[start+2]);
        let version = ink_number(answer[start+3]);
        if key < 0 || fate < 0 || saved < 0 || version < 0 { results.clear(); return false; }
        results.push(SectionResult {key,fate,saved,version});
    }
    return true;
}

fn describe_restore(note: u8[>..]&, outcomes: const SectionResult[:], before: const SectionResult[:], migrated: const i64[:]) {
    var changes: u8[>..] = [];
    var read: i64 = 0;
    var kept: i64 = 0;
    for outcome in outcomes {
        let key = outcome.key;
        var fate = outcome.fate;
        var saved = outcome.saved;
        if fate == 0 && contains(migrated,key) {
            for original in before {
                if original.key == key { fate = 5; saved = original.saved; break; }
            }
        }
        if fate != 4 { read += 1; }
        if fate == 0 { kept += 1; continue; }
        changes.append("; ");
        if fate == 1 || fate == 5 {
            format(changes,"migrated section ",key," from version ",saved," to ",outcome.version);
            if fate == 5 { changes.append(" as saved.json declares"); }
        } else if fate == 2 {
            format(changes,"reset section ",key," (version ",saved," has no migration to ",outcome.version,")");
        } else if fate == 3 { format(changes,"started section ",key," afresh (the state has none)"); }
        else if fate == 4 { format(changes,"dropped section ",key," (no longer saved)"); }
        else { format(changes,"section ",key,": unknown fate ",fate); }
    }
    if changes.len > 0 {
        format(note,"; kept ",kept," of ",read," saved sections",changes);
        const if WEB_GUEST { page_note(note); }
        else { write_stderr(str(note,"\n")); }
    }
}

fn describe_scene(note: u8[>..]&,a: const StateAdapter&, answer: const f32[:]) {
    var results: SectionResult[>..] = [];
    if read_outcomes(a,answer,results) {
        var before: SectionResult[>..] = [];
        var migrated: i64[>..] = [];
        describe_restore(note,results,before,migrated);
    }
}

fn convert_value(a: const StateAdapter&, copies: const FieldCopy[:], old: const f32[:], out: f32[>..]&) {
    for item in copies {
        if item.from >= 0 { out.append(old[item.from..item.from+item.count]); }
        else {
            let at = -1-item.from;
            out.append(a.defaults[at..at+item.count]);
        }
    }
}

fn convert_section(a: const StateAdapter&, t: PersistType, section: SavedSection, lanes: const f32[:],
                   version: i64, out: f32[>..]&, err: u8[>..]&) -> bool {
    let source = saved_version(a,t,section.version);
    let target = saved_version(a,t,version);
    if source < 0 || target < 0 { err.append("undeclared saved version"); return false; }
    let old = a.layouts[source];
    let next = a.layouts[target];
    var copies: FieldCopy[>..] = [];
    if !field_copies(a,old,next,copies,err) { return false; }
    let component = t.kind == INK_COMPONENT || t.kind == INK_SNAP_COMPONENT;
    let snapshot = t.kind == INK_SNAP_RESOURCE;
    var length = next.width;
    if component {
        if old.width != section.width || lanes.len%(old.width+1) != 0 {
            err.append("saved component width or record count does not match"); return false;
        }
        length = (lanes.len/(old.width+1))*(next.width+1);
    } else if snapshot {
        if lanes.len != 1+2*old.width || ink_number(lanes[0]) != old.width {
            err.append("invalid snapshotted resource width"); return false;
        }
        length = 1+2*next.width;
    } else if lanes.len != old.width { err.append("invalid resource width"); return false; }
    if out.len+4+length > MAX_STATE_FLOATS { err.append("migrated state exceeds the lane limit"); return false; }
    out.push(section.key as f32);
    out.push(version as f32);
    out.push(if component { next.width as f32 } else { 0.0 });
    out.push(length as f32);
    if component {
        var at: i64 = 0;
        while at < lanes.len {
            if lanes[at] == 1.0 {
                out.push(1.0);
                convert_value(a,copies,lanes[at+1..at+1+old.width],out);
            } else { out.resize(out.len+1+next.width,0.0); }
            at += old.width+1;
        }
    } else if snapshot {
        out.push(next.width as f32);
        convert_value(a,copies,lanes[1..1+old.width],out);
        convert_value(a,copies,lanes[1+old.width..],out);
    } else { convert_value(a,copies,lanes,out); }
    return true;
}

fn migrate_resets(a: const StateAdapter&, state: const f32[:], outcomes: const SectionResult[:],
                  out: f32[>..]&, migrated: i64[>..]&, err: u8[>..]&) -> bool {
    var targets: SectionResult[>..] = [];
    for result in outcomes {
        if result.fate != 2 { continue; }
        let index = saved_key(a,result.key);
        if index < 0 { continue; }
        let t = a.types[index];
        let source = saved_version(a,t,result.saved);
        let target = saved_version(a,t,result.version);
        if source < 0 || target < 0 { continue; }
        var copies: FieldCopy[>..] = [];
        var reason: u8[>..] = [];
        if field_copies(a,a.layouts[source],a.layouts[target],copies,reason) { targets.push(result); }
    }
    if targets.len == 0 { return true; }
    var sections: SavedSection[>..] = [];
    if !saved_sections(a,state,sections) { err.append("invalid saved state sections"); return false; }
    out.append(state[..3]);
    for section in sections {
        var version = section.version;
        for result in targets {
            if section.key == result.key { version = result.version; break; }
        }
        let end = section.start+section.len;
        if version == section.version {
            if out.len+4+section.len > MAX_STATE_FLOATS { err.append("migrated state exceeds the lane limit"); return false; }
            out.append(state[section.start-4..end]);
        } else {
            let index = saved_key(a,section.key);
            if !convert_section(a,a.types[index],section,state[section.start..end],version,out,err) { return false; }
            migrated.push(section.key);
        }
    }
    for v in out { if !is_finite_f32(v) { err.append("nonfinite migrated state"); return false; } }
    return true;
}

// Ink persist stores tunable overrides as id/value pairs in section 11.
// Last write wins. Dev tools enumerate the result by numeric id.
fn ink_tuned(a: const StateAdapter&,state: const f32[:],out: f32[>..]&) -> bool {
    var sections: SavedSection[>..] = [];
    if !saved_sections(a,state,sections) { return false; }
    var offsets: i64[>..] = [];
    for section in sections {
        if section.key != 11 { continue; }
        if section.len%2 != 0 { return false; }
        for i in section.len/2 {
            let at = section.start+i*2;
            if ink_number(state[at]) < 0 || state[at] > 16777215.0 { return false; }
            offsets.push(at);
        }
    }
    sort(offsets) { x,y => state[x] < state[y] || (state[x] == state[y] && x < y) };
    for at,i in offsets {
        if i+1 < offsets.len && state[at] == state[offsets[i+1]] { continue; }
        if out.len+2 > MAX_SERVICE_DATA+4 { break; }
        out.push(state[at]); out.push(state[at+1]);
    }
    return true;
}
