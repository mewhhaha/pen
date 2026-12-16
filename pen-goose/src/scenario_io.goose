// Session test command protocol. The driver and game exchange only copied
// numeric arrays. Decode each request in full before changing the game.
import std;
import os;
import json;
import assets;
import packets;
import protocol;
import script;
import wasm_dec;
import guest;

const SCENARIO_REPLY: i64 = 3;

struct ScenarioTarget {
    id: i64 = -1,
    x: f32 = 0.0, y: f32 = 0.0,
    width: f32 = 0.0, height: f32 = 0.0,
    disabled: bool = false,
}

root struct Scenario {
    out: u8[>..] = [],
    golden: u8[>..] = [],
    update: bool = false,
    deadline: i64 = 0,
    error: u8[>..] = [],
    artifacts: u8[>..] = [],
    trace: u8[>..] = [],
    commands: i64 = 0,
    op: i64 = -1,
    ticks: i64 = 0,
    assertions: i64 = 0,
    finished: bool = false,
    returned: bool = false,
    launched: bool = false,
    saved: bool = false,
    width: i64 = 0,
    height: i64 = 0,
    stop_at: i64 = 0,
    phase: i64 = 0,
    key: f32 = 0.0,
    text: u8[>..] = [],
    role: i64 = 0,
    previous: ScenarioTarget = ScenarioTarget {},
    do_compare: bool = false,
    tolerance: f64 = 0.0,
}

fn safe_scenario_name(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 128 { return false; }
    for ch in name {
        if !(ch >= 'A' && ch <= 'Z') && !(ch >= 'a' && ch <= 'z') &&
           !(ch >= '0' && ch <= '9') && ch != '-' && ch != '_' { return false; }
    }
    return true;
}

fn scenario_error(s: Scenario&, text: const u8[:]) -> bool {
    if s.error.len == 0 { s.error.append(text); }
    return false;
}

fn scenario_deadline(s: Scenario&) -> bool {
    return clock_ns() <= s.deadline || scenario_error(s,"session exceeded its wall-clock deadline");
}

fn scenario_artifact_error(s: Scenario&, text: const u8[:]) {
    if s.artifacts.len > 0 { s.artifacts.push(','); }
    json::format_string(s.artifacts,text);
}

fn scenario_end(s: Scenario&) {
    if s.op < 0 { return; }
    format(s.trace,",\"after_tick\":",s.ticks,",\"status\":");
    if s.error.len == 0 { s.trace.append("\"ok\""); }
    else {
        s.trace.append("\"failed\",\"error\":");
        json::format_string(s.trace,s.error);
    }
    s.trace.push('}');
    s.op = -1;
}

fn scenario_report(s: Scenario&) -> bool {
    scenario_end(s);
    var out: u8[>..] = [];
    let passed = s.returned && s.finished && s.error.len == 0 && s.artifacts.len == 0;
    format(out,"{\"version\":1,\"passed\":",passed,",\"error\":");
    if s.error.len == 0 { out.append("null"); }
    else { json::format_string(out,s.error); }
    format(out,",\"ticks\":",s.ticks,",\"actions\":[",s.trace,"],\"artifact_errors\":[",s.artifacts,"]}\n");
    if !write_file(str(s.out,"/trace.json"),out) { write_stderr("could not write scenario trace\n"); return false; }
    return passed;
}

fn scenario_text(values: const f32[:], first: i64, out: u8[>..]&) -> i64 {
    let count,ok = check_count(values,first,256);
    if !ok || first+1+count > values.len { return -1; }
    out.clear();
    for x in values[first+1..first+1+count] {
        let c,valid = whole_nonneg(x);
        if !valid || c == 0 || c > 0x10ffff || (c >= 0xd800 && c <= 0xdfff) { return -1; }
        push_utf8(out,c);
    }
    return first+1+count;
}

fn trace_numbers(out: u8[>..]&, values: const f32[:]) {
    out.push('[');
    for value,i in values {
        if i != 0 { out.push(','); }
        format(out,value as f64);
    }
    out.push(']');
}

fn scenario_equal(s: Scenario&, v: const f32[:]) -> bool {
    let start = scenario_text(v,2,s.text);
    if start < 0 { return scenario_error(s,"invalid assertion label"); }
    let n,first = check_count(v,start,4096);
    let at = start+1+n;
    let m,second = check_count(v,at,4096);
    if !first || !second || at+1+m != v.len { return scenario_error(s,"invalid assertion arrays"); }
    let expected = v[start+1..at];
    let actual = v[at+1..];
    s.trace.append(",\"assertion\":{\"label\":");
    json::format_string(s.trace,s.text);
    s.trace.append(",\"expected\":"); trace_numbers(s.trace,expected);
    s.trace.append(",\"actual\":"); trace_numbers(s.trace,actual);
    s.trace.push('}');
    var equal = n == m;
    for i in min(n,m) { if actual[i] != expected[i] { equal = false; break; } }
    if !equal {
        format(s.error,s.text,": expected ");
        trace_numbers(s.error,expected);
        s.error.append(", received ");
        trace_numbers(s.error,actual);
        return false;
    }
    s.assertions += 1;
    return true;
}

fn scenario_launch(s: Scenario&, v: const f32[:], bundle: const u8[:]) -> bool {
    if s.launched { return scenario_error(s,"each test launches exactly one isolated session"); }
    if v.len < 6 { return scenario_error(s,"truncated launch command"); }
    let w,wok = whole_nonneg(v[2]);
    let h,hok = whole_nonneg(v[3]);
    let schema,valid = validate_schema_f32(v[4]);
    let lanes,counted = check_count(v,5,MAX_STATE_FLOATS);
    if !wok || !hok || w < 64 || h < 64 || w > 2048 || h > 2048 {
        return scenario_error(s,"viewport must be 64..2048 pixels per side");
    }
    if !valid || !counted || lanes+6 != v.len { return scenario_error(s,"invalid initial save"); }
    s.width = w;
    s.height = h;
    format(s.trace,",\"viewport\":[",w,",",h,"],\"initial_lanes\":",lanes);
    var save: u8[>..] = [];
    encode_save_file(schema,v[6..],save);
    let data = str(s.out,"/data");
    if !make_dir(data) || !write_file(str(data,"/quicksave.bin"),save) ||
        !write_file(str(s.out,"/initial.bin"),save) { return scenario_error(s,"cannot write initial save"); }
    let scene = str(bundle,"/main.scene");
    if file_exists(scene) {
        var raw: u8[>..] = [];
        if !read_file(scene,raw) || !write_file(str(data,"/start.scene"),raw) {
            return scenario_error(s,"cannot stage initial scene");
        }
    }
    s.launched = true;
    return true;
}

fn scenario_begin(s: Scenario&, v: const f32[:], bundle: const u8[:]) -> bool {
    if s.finished { return scenario_error(s,"session commands after finish"); }
    if s.commands >= 10000 { return scenario_error(s,"session command limit exceeded"); }
    if !scenario_deadline(s) { return false; }
    if v.len < 2 || v[0] != 1.0 { return scenario_error(s,"unsupported session driver version"); }
    let op,ok = whole_nonneg(v[1]);
    if !ok || op >= TEST_DRIVER_OP_COUNT { return scenario_error(s,"unknown session command"); }
    if s.commands > 0 { s.trace.push(','); }
    s.commands += 1;
    s.op = op;
    s.phase = 0;
    format(s.trace,"{\"action\":\"",TEST_DRIVER_OP_NAMES[op],"\",\"before_tick\":",s.ticks);
    if !all_f32_finite(v) { return scenario_error(s,"nonfinite session command value"); }
    if op == TEST_DRIVER_OP_LAUNCH { return scenario_launch(s,v,bundle); }
    if !s.launched { return scenario_error(s,"launch a game before issuing session commands"); }
    if op == TEST_DRIVER_OP_STEP {
        let ticks,valid = check_count(v,2,3600);
        if !valid || v.len != 3 { return scenario_error(s,"a step is bounded to 3600 ticks"); }
        s.stop_at = s.ticks+ticks;
    } else if op == TEST_DRIVER_OP_CLICK || op == TEST_DRIVER_OP_VISIBLE || op == TEST_DRIVER_OP_HIDDEN {
        let role,known = check_count(v,2,UI_ROLE_COUNT-1);
        let ticks,valid = check_count(v,3,3600);
        if !known || !valid || scenario_text(v,4,s.text) != v.len { return scenario_error(s,"invalid selector or wait bound"); }
        s.role = role;
        s.stop_at = s.ticks+ticks;
        s.previous = ScenarioTarget {};
        format(s.trace,",\"selector\":{\"role\":\"",UI_ROLE_NAMES[role],"\",\"name\":");
        json::format_string(s.trace,s.text);
        s.trace.push('}');
    } else if op == TEST_DRIVER_OP_PRESS {
        if scenario_text(v,2,s.text) != v.len { return scenario_error(s,"invalid key"); }
        var sc = ScriptRunner {};
        var builder = ScriptBuilder { steps: sc.steps, text: sc.text };
        add_key(builder,STEP_KEY,s.text);
        if sc.steps.len != 1 || sc.steps[0].a == 0.0 { return scenario_error(s,"unknown key"); }
        s.key = sc.steps[0].a as! f32;
        s.trace.append(",\"key\":"); json::format_string(s.trace,s.text);
    } else if op == TEST_DRIVER_OP_EQUAL { return scenario_equal(s,v); }
    else if op == TEST_DRIVER_OP_SCREENSHOT {
        if v.len < 5 || (v[2] != 0.0 && v[2] != 1.0) || v[3] < 0.0 || v[3] > 1.0 ||
            scenario_text(v,4,s.text) != v.len || !safe_scenario_name(s.text) {
            return scenario_error(s,"invalid screenshot request or unsafe artifact name");
        }
        s.do_compare = v[2] == 1.0;
        s.tolerance = v[3] as f64;
        format(s.trace,",\"screenshot\":\"",s.text,".png\"");
    } else if v.len != 2 { return scenario_error(s,"trailing session command values"); }
    return true;
}
