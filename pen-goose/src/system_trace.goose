// Optional developer protocol. A guest advertises main_trace explicitly.
// Nested timing markers are consumed here and never enter game packets.
import std;
import os;
import json;
import packets;
import protocol;
import session_state;
import system_types;
import wasm_dec;
import wasm_vm;

const SYSTEM_MAGIC: f32 = -4670544.0;
const GUEST_STAGE: i64 = 7;

fn trace_metered(s: const PenSession&) -> bool {
    let capture = s.capture;
    return capture && capture.path.len != 0;
}

fn systems_file(capture: SystemCapture&) -> bool {
    if !env("PEN_TRACE_SYSTEMS",capture.path) { return true; }
    var raw: u8[>..] = [];
    if env("PEN_TRACE_LIMIT",raw) {
        let n,ok = parse_int(raw);
        if !ok || n <= 0 { write_stderr("trace event limit must be positive\n"); return false; }
        capture.limit = n;
    }
    if !write_file(capture.path,"{\"traceEvents\":[") {
        write_stderr(str("cannot open system trace ",capture.path,"\n")); return false;
    }
    capture.origin = clock_ns();
    return true;
}

fn systems_bind(s: PenSession&, m: const WasmModule&, vm: WasmVm&) -> bool {
    s.systems.active = false;
    vm.trace_allocator = -1;
    let capture = s.capture;
    if !capture { return true; }
    let file = capture.path.len > 0;
    for sig in m.signatures {
        if mod_str(m,sig.name) != "main_trace" { continue; }
        let idx = mod_find_export(m,"main_trace",0);
        if m.abi_kind != ABI_SQUID || sig.parameter != VTYPE_CALLBACK || sig.result != VTYPE_UNIT ||
           sig.callback_in != VTYPE_ARRAY_F32 || sig.callback_out != VTYPE_ARRAY_F32 ||
           idx < 0 || idx >= m.funcs.len || m.funcs[idx].is_import ||
           !vm_types_equal(m,m.funcs[idx].type_idx,m.funcs[s.main_func].type_idx) {
            s.err.append("main_trace must have the same signature as main"); return false;
        }
        if file {
            let allocation = mod_find_export(m,"squid:allocation",0);
            if !hook_signature(m,allocation,true,true) {
                s.err.append("system tracing needs squid:allocation (i32) -> i32"); return false;
            }
            vm.trace_allocator = allocation;
        }
        s.main_func = idx;
        capture.guests += 1;
        s.systems.guest = capture.guests;
        s.systems.frame = 0;
        s.systems.active = true;
        return true;
    }
    if file { s.err.append("system tracing needs a main_trace entrypoint"); return false; }
    return true;
}

fn system_stage(n: i64) -> const u8[:] {
    let labels: const u8[:][8] = ["Start","Route","Interface","Event","Update","Render","Settle","Guest"];
    return labels[n];
}

fn system_name(pool: const u8[:], r: SystemRow) -> const u8[:] {
    return pool[r.name.start..r.name.start+r.name.len];
}

fn system_enter(s: PenSession&, stage: i64, id: i64, name: const u8[:]) -> bool {
    let capture = s.capture;
    if !capture { return false; }
    var index = capture.rows.len;
    for row,i in capture.rows {
        if stage == row.stage && id == row.id && system_name(capture.names,row) == name {
            index = i; break;
        }
    }
    if index == capture.rows.len {
        if index >= 4096 { s.err.append("too many distinct traced systems"); return false; }
        let span = StrSpan {capture.names.len,name.len};
        capture.names.append(name);
        capture.rows.push(SystemRow {stage:stage,id:id,name:span});
    }
    s.trace_stack.push(SystemSpan {index,0,0,0});
    return true;
}

// Start after returning the marker's empty array, excluding that
// allocation from the inner system while counting it for its parent.
fn system_resume(s: PenSession&, vm: const WasmVm&) {
    let at = s.trace_stack.len-1;
    s.trace_stack[at].bytes = vm.trace_bytes;
    s.trace_stack[at].allocations = vm.trace_allocations;
    s.trace_stack[at].start = clock_ns();
}

fn system_command(s: PenSession&, vm: const WasmVm&, op: i64) -> bool {
    if op == OP_FRAME { s.systems.frame += 1; }
    if !trace_metered(s) || op < OP_CREATE || op > OP_LOAD_SCENE { return true; }
    let names: const u8[:][6] = ["Create","Frame","Snapshot","Restore","Scene","LoadScene"];
    if !system_enter(s,GUEST_STAGE,0,names[op-1]) { return false; }
    system_resume(s,vm);
    return true;
}

fn system_accumulate(t: SystemTotal&, ns: i64, bytes: i64, allocations: i64, aborted: bool) {
    t.calls += 1;
    t.ns += ns;
    t.peak = max(t.peak,ns);
    t.bytes += bytes;
    t.allocations += allocations;
    if aborted { t.aborted += 1; }
}

fn system_flush(s: PenSession&, capture: const SystemCapture&) -> bool {
    if s.trace_events.len == 0 { return true; }
    if !append_file(capture.path,s.trace_events) { s.err.append("cannot write system trace"); return false; }
    s.trace_events.clear();
    return true;
}

fn system_exit(s: PenSession&, vm: const WasmVm&, now: i64, aborted: bool) -> bool {
    let capture = s.capture;
    if !capture { return false; }
    let span = s.trace_stack[s.trace_stack.len-1];
    s.trace_stack.pop();
    let row = capture.rows[span.row];
    let bytes = vm.trace_bytes-span.bytes;
    let count = vm.trace_allocations-span.allocations;
    let ns = now-span.start;
    if row.stage != GUEST_STAGE && capture.enabled {
        system_accumulate(capture.rows[span.row].live,ns,bytes,count,aborted);
    }
    if capture.path.len == 0 { return true; }
    system_accumulate(capture.rows[span.row].total,ns,bytes,count,aborted);
    if capture.written >= capture.limit { capture.dropped += 1; return true; }
    if capture.written != 0 { s.trace_events.append(",\n"); }
    capture.written += 1;
    s.trace_events.append("{\"name\":");
    json::format_string(s.trace_events,system_name(capture.names,row));
    format(s.trace_events,",\"cat\":\"",system_stage(row.stage),"\",\"ph\":\"X\",\"pid\":1,\"tid\":",s.systems.guest,
           ",\"ts\":",(span.start-capture.origin)/1000.0,",\"dur\":",ns/1000.0,
           ",\"args\":{\"system\":",row.id,",\"frame\":",s.systems.frame,",\"allocated_bytes\":",bytes,
           ",\"allocations\":",count,",\"aborted\":",aborted,"}}");
    return s.trace_events.len < 32768 || system_flush(s,capture);
}

fn system_marker(s: PenSession&, vm: const WasmVm&, now: i64) -> bool {
    let capture = s.capture;
    if !capture { return false; }
    let p = s.raw_resp[..];
    if p.len < 4 || p.len > 260 { s.err.append("invalid system trace marker"); return false; }
    let phase,a = whole_nonneg(p[1]);
    let stage,b = whole_nonneg(p[2]);
    let id,c = whole_nonneg(p[3]);
    if !a || !b || !c || phase > 1 || stage > 6 {
        s.err.append("invalid system trace marker number"); return false;
    }
    if phase == 1 {
        if s.trace_stack.len >= 128 && capture.rows[s.trace_stack[s.trace_stack.len-128].row].stage != GUEST_STAGE {
            s.err.append("system trace nesting limit exceeded"); return false;
        }
        var name: u8[>..] = [];
        for code in p[4..] {
            let cp,ok = whole_nonneg(code);
            if !ok || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff) {
                s.err.append("invalid system trace name"); return false;
            }
            push_utf8_cp(name,cp as u32);
        }
        if name.len == 0 { format(name,"system ",id); }
        return system_enter(s,stage,id,name);
    }
    if p.len != 4 || s.trace_stack.len == 0 {
        s.err.append("invalid system trace end marker"); return false;
    }
    let row = capture.rows[s.trace_stack[s.trace_stack.len-1].row];
    if row.id != id || row.stage != stage {
        s.err.append("mismatched system trace end"); return false;
    }
    return system_exit(s,vm,now,false);
}

fn system_finish(s: PenSession&, vm: const WasmVm&, now: i64, aborted: bool) -> bool {
    let capture = s.capture;
    if !capture { return false; }
    while s.trace_stack.len > 0 {
        let span = s.trace_stack[s.trace_stack.len-1];
        if !aborted && capture.rows[span.row].stage != GUEST_STAGE {
            s.err.append("guest yielded a response inside a system trace"); return false;
        }
        if !system_exit(s,vm,now,aborted) { return false; }
    }
    return system_flush(s,capture);
}

fn system_close(capture: SystemCapture&) -> bool {
    if capture.path.len == 0 { return true; }
    if !append_file(capture.path,str("],\"displayTimeUnit\":\"ms\",\"droppedEvents\":",capture.dropped,"}\n")) {
        return false;
    }
    let pool = capture.names[..];
    sort(capture.rows) { a,b =>
        let stage = compare(system_stage(a.stage),system_stage(b.stage));
        let name = compare(system_name(pool,a),system_name(pool,b));
        stage < 0 || (stage == 0 && (name < 0 || (name == 0 && a.id < b.id)))
    };
    var out: u8[>..] = [];
    format(out,"{\"dropped_events\":",capture.dropped,",\"systems\":[");
    var first = true;
    for row in capture.rows {
        let t = row.total;
        if t.calls == 0 { continue; }
        if !first { out.push(','); }
        first = false;
        out.append("\n{\"name\":");
        json::format_string(out,system_name(pool,row));
        format(out,",\"stage\":\"",system_stage(row.stage),"\",\"system\":",row.id,",\"calls\":",t.calls,
               ",\"total_us\":",t.ns/1000.0,",\"mean_us\":",t.ns/1000.0/t.calls,",\"max_us\":",t.peak/1000.0,
               ",\"allocated_bytes\":",t.bytes,",\"mean_allocated_bytes\":",(t.bytes as f64)/t.calls,
               ",\"allocations\":",t.allocations,",\"aborted\":",t.aborted,"}");
    }
    out.append("\n]}\n");
    var end = capture.path.len;
    for i in capture.path.len {
        let at = capture.path.len-1-i;
        if capture.path[at] == '/' { break; }
        if capture.path[at] == '.' && at > 0 && capture.path[at-1] != '/' { end = at; break; }
    }
    return write_file(str(capture.path[..end],".summary.json"),out);
}

fn systems_page(s: PenSession&, enabled: bool, first: i64, reply: f32[>..]&) {
    let capture = s.capture;
    if !capture || !s.systems.active { reply[1] = SERVICE_STATUS_UNAVAILABLE as f32; return; }
    capture.enabled = enabled;
    let pool = capture.names[..];
    if !enabled || first == 0 {
        capture.page.clear();
        for &row in capture.rows {
            if enabled && row.stage < GUEST_STAGE { capture.page.push(row); }
            row.live = SystemTotal {};
        }
        if !enabled { return; }
        sort(capture.page) { a,b =>
            a.stage < b.stage || (a.stage == b.stage && (a.id < b.id ||
                (a.id == b.id && compare(system_name(pool,a),system_name(pool,b)) < 0)))
        };
    }
    reply[2] = capture.page.len as f32;
    if first >= capture.page.len { return; }
    for i in first..min(first+64,capture.page.len) {
        let row = capture.page[i];
        let t = row.live;
        let counts = capture.path.len != 0 && t.calls > 0;
        reply.push(row.stage as f32);
        reply.push(row.id as f32);
        reply.push(t.calls as f32);
        reply.push(if t.calls > 0 { (t.ns/1000000.0/t.calls) as f32 } else { -1.0 });
        reply.push(if t.calls > 0 { (t.peak/1000000.0) as f32 } else { -1.0 });
        reply.push(0.0);
        reply.push(if counts { ((t.bytes as f64)/t.calls) as f32 } else { -1.0 });
        reply.push(if counts { ((t.allocations as f64)/t.calls) as f32 } else { -1.0 });
        let at = reply.len;
        reply.push(0.0);
        utf8_to_codepoints(system_name(pool,row),reply);
        reply[at] = (reply.len-at-1) as f32;
        if reply.len > MAX_SERVICE_DATA+4 { reply.resize(at-8,0.0); break; }
    }
}
