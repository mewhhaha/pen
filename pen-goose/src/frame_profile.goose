// Optional native session diagnostics. The console and command line
// share the measured phases of each completed frame.
import std;
import os;
import assets;
import gpu;
import protocol;
import packets;

const SAMPLE_WIDTH: i64 = DEVTOOLS_FRAME_PACKET+1;

root struct FrameProfile {
    smoke: i64 = -1,
    log: bool = false,
    active: bool = false,
    warmup: i64 = 90,
    wanted: i64 = -1,
    previous: i64 = 0,
    samples: f32[>..] = [],
    trace: u8[>..] = [],
}

fn frame_count_env(name: const u8[:], out: i64&) -> bool {
    var raw: u8[>..] = [];
    if !env(name,raw) { return true; }
    let count,ok = parse_int(raw);
    if !ok || count < 0 {
        write_stderr(str("error: expected a nonnegative frame count for ",name,"\n"));
        return false;
    }
    out = count;
    return true;
}

fn configure_profile(p: FrameProfile&) -> bool {
    if !frame_count_env("PEN_SMOKE_FRAMES",p.smoke) || !frame_count_env("PEN_PROFILE_FRAMES",p.wanted) { return false; }
    if p.wanted >= 0 {
        if !frame_count_env("PEN_PROFILE_WARMUP",p.warmup) { return false; }
        let _ = env("PEN_TRACE_OUT",p.trace);
    }
    var raw: u8[>..] = [];
    p.log = env("PEN_FRAME_TIMES",raw);
    p.active = p.log || p.wanted >= 0;
    return true;
}

fn phase_name(i: i64) -> const u8[:] {
    if i == DEVTOOLS_FRAME_GUEST { return "guest"; }
    if i == DEVTOOLS_FRAME_WAIT { return "wait"; }
    if i == DEVTOOLS_FRAME_DECODE { return "decode"; }
    if i == DEVTOOLS_FRAME_VALIDATE { return "validate"; }
    if i == DEVTOOLS_FRAME_RENDER { return "render"; }
    if i == DEVTOOLS_FRAME_ACQUIRE { return "acquire"; }
    if i == DEVTOOLS_FRAME_PRESENT { return "present"; }
    if i == DEVTOOLS_FRAME_PACE { return "pace"; }
    if i == DEVTOOLS_FRAME_HOUSEKEEPING { return "housekeeping"; }
    return "total";
}

fn phase_ms(out: u8[>..]&, value: f32, scale: i64) {
    let n = (value*scale+0.5) as! i64;
    format(out,n/scale,".");
    let frac = n%scale;
    if scale == 1000 && frac < 100 { out.push('0'); }
    if frac < 10 { out.push('0'); }
    format(out,frac);
}

fn trace_phase(out: u8[>..]&, name: const u8[:], lane: i64, frame: i64, start: f64, duration: f64) {
    format(out,"{\"name\":\"",name,"\",\"cat\":\"frame\",\"ph\":\"X\",\"pid\":1,\"tid\":",lane,
           ",\"ts\":",start,",\"dur\":",duration,",\"args\":{\"frame\":",frame,"}},");
}

fn profile_trace(p: const FrameProfile&) {
    var out = str("{\"displayTimeUnit\":\"ms\",\"traceEvents\":[");
    let count = p.samples.len/SAMPLE_WIDTH;
    var start = 0.0;
    for i in count {
        if i > 0 { out.push(','); }
        let row = p.samples[i*SAMPLE_WIDTH..];
        let total = row[DEVTOOLS_FRAME_TOTAL] as f64;
        let guest = row[DEVTOOLS_FRAME_GUEST] as f64;
        trace_phase(out,"frame",0,i,start,total*1000.0);
        // Guest and host wait overlap even in synchronous execution.
        trace_phase(out,"guest",1,i,start,guest*1000.0);
        var at = start;
        for j in DEVTOOLS_FRAME_WAIT..DEVTOOLS_FRAME_TOTAL {
            let duration = (row[j] as f64)*1000.0;
            let lane: i64 = if j >= DEVTOOLS_FRAME_RENDER && j <= DEVTOOLS_FRAME_PACE { 3 } else { 2 };
            trace_phase(out,phase_name(j),lane,i,at,duration);
            at += duration;
        }
        format(out,"{\"name\":\"packet_bytes\",\"cat\":\"counters\",\"ph\":\"C\",\"ts\":",start,
               ",\"pid\":1,\"args\":{\"bytes\":",row[DEVTOOLS_FRAME_PACKET] as i64,"}}");
        // Without warmup the first interval is measured at sample two.
        let k = if p.warmup == 0 { i+1 } else { i };
        let interval = if k < count { p.samples[k*SAMPLE_WIDTH] as f64 } else { 0.0 };
        let step = if interval > 0.0 { interval*1000.0 } else { max(at-start,max(total,guest)*1000.0) };
        start += max(1.0,step);
    }
    out.append("]}");
    if !ensure_directory(path_dir(p.trace)) || !write_file(p.trace,out) {
        write_stderr(str("failed writing Chrome trace to ",p.trace,"\n"));
    }
}

fn frame_medians(p: const FrameProfile&, overlap: bool) {
    let count = p.samples.len/SAMPLE_WIDTH;
    var medians: f32[SAMPLE_WIDTH] = [0.0;SAMPLE_WIDTH];
    var column: f32[>..] = [];
    for j in SAMPLE_WIDTH {
        column.clear();
        for i in count {
            if i == 0 && j == DEVTOOLS_FRAME_INTERVAL && p.warmup == 0 { continue; }
            column.push(p.samples[i*SAMPLE_WIDTH+j]);
        }
        if column.len > 0 { sort(column); medians[j] = column[column.len/2]; }
    }
    var line = str("profile of ",count,if overlap { " overlapped" } else { "" }," frames (medians, ms):");
    for j in DEVTOOLS_FRAME_GUEST..DEVTOOLS_FRAME_TOTAL+1 {
        if j == DEVTOOLS_FRAME_WAIT { line.append(" (waited for "); }
        else { format(line," ",phase_name(j)," "); }
        phase_ms(line,medians[j],100);
        if j == DEVTOOLS_FRAME_WAIT { line.push(')'); }
        if j != DEVTOOLS_FRAME_GUEST && j != DEVTOOLS_FRAME_TOTAL { line.push(','); }
    }
    line.append("; frame interval ");
    phase_ms(line,medians[0],100);
    format(line,"; packet ",(medians[DEVTOOLS_FRAME_PACKET]/1024.0+0.5) as! i64," KB\n");
    write_stderr(line);
    if p.trace.len > 0 { profile_trace(p); }
}

fn submission_log(number: i64, stats: const DrawStats&) {
    let b = stats.boundaries;
    let d = stats.device_ms;
    var line = str("submission ",number,": setup ");
    phase_ms(line,((b[1]-b[0])/1000000.0) as f32,1000);
    line.append(" batches ");
    phase_ms(line,((b[3]-b[2])/1000000.0) as f32,1000);
    line.append(" items ");
    phase_ms(line,((b[2]-b[1])/1000000.0) as f32,1000);
    line.append(" resources ");
    phase_ms(line,((b[4]-b[3])/1000000.0) as f32,1000);
    line.append(" encode ");
    phase_ms(line,((b[5]-b[4])/1000000.0) as f32+d[0],1000);
    line.append(" finish ");
    phase_ms(line,d[1],1000);
    line.append(" submit ");
    phase_ms(line,d[2],1000);
    // Shadow draws go directly into the pass, with no render bundles.
    line.append(" ms shadow_reused 0 shadow_recorded 0\n");
    write_stderr(line);
}

fn sample_frame(p: FrameProfile&, number: i64, phases: const f32[:], bytes: i64, overlap: bool,
                stats: const DrawStats&, layout: const PacketLayout&) -> bool {
    let now = clock_ns();
    if p.log {
        var line = str("frame ",number,":");
        for j in DEVTOOLS_FRAME_GUEST..DEVTOOLS_FRAME_TOTAL+1 {
            format(line," ",phase_name(j)," ");
            phase_ms(line,phases[j],1000);
        }
        let texels = layout.fields_lanes-layout.fields_count*FIELD_FLOATS;
        format(line," ms uploads ",stats.instance_bytes," ",stats.instance_writes,
               " fields ",stats.field_bytes," ",stats.field_writes," ",texels,"\n");
        write_stderr(line);
        if stats.boundaries[0] != 0 { submission_log(number,stats); }
    }
    if p.wanted < 0 { return false; }
    if number > p.warmup {
        let elapsed = if p.previous == 0 { 0 } else { now-p.previous };
        p.samples.push((elapsed/1000000.0) as! f32);
        p.samples.append(phases[DEVTOOLS_FRAME_GUEST..DEVTOOLS_FRAME_TOTAL+1]);
        p.samples.push(bytes as f32);
    }
    p.previous = now;
    if p.samples.len/SAMPLE_WIDTH < p.wanted { return false; }
    frame_medians(p,overlap);
    return true;
}
