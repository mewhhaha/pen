// Optional native session diagnostics. The console and command line
// share the measured phases of each completed frame.
import std;
import os;
import assets;
import gpu;
import gpu_wire;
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
    submissions: f32[>..] = [],
    gpu: f32[>..] = [],
    last_gpu: i64 = 0,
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

const FRAME_NAMES: const u8[:][SAMPLE_WIDTH] = [
    "interval","guest","wait","decode","validate","render","acquire","present","pace","housekeeping","total","packet",
];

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
            trace_phase(out,FRAME_NAMES[j],lane,i,at,duration);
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
        else { format(line," ",FRAME_NAMES[j]," "); }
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

const SUBMISSION_NAMES: const u8[:][7] = ["setup","batches","items","resources","encode","finish","submit"];
const GPU_NAMES: const u8[:][G_TIME_COUNT] = [
    "shadow","culling","scene_other","post","overlay","total","volume","probe_trace","probe_blend",
    "probe_borders","probe_relocate","probe_pack","subsurface","opaque_resolve","reflections","velocity",
    "direct_shadows","geometry","depth_pyramid","decals_swarm","ray_trace","reservoirs","denoise",
    "ray_composite","transparent","outline",
];

fn submission_times(stats: const DrawStats&) -> f32[7] {
    let b = stats.boundaries;
    let d = stats.device_ms;
    return [((b[1]-b[0])/1000000.0) as f32,((b[3]-b[2])/1000000.0) as f32,
            ((b[2]-b[1])/1000000.0) as f32,((b[4]-b[3])/1000000.0) as f32,
            ((b[5]-b[4])/1000000.0) as f32+d[0],d[1],d[2]];
}

fn submission_log(number: i64, stats: const DrawStats&) {
    var line = str("submission ",number,":");
    let values = submission_times(stats);
    for value,i in values {
        format(line," ",SUBMISSION_NAMES[i]," ");
        phase_ms(line,value,1000);
    }
    format(line," ms shadow_reused ",stats.shadow_reused," shadow_recorded ",stats.shadow_recorded,"\n");
    write_stderr(line);
}

fn profile_table(out: u8[>..]&, title: const u8[:], rows: const f32[:], names: const u8[:][:], first: i64 = 0, end: i64 = -1) {
    let width = names.len;
    let count = rows.len/width;
    if count == 0 { return; }
    format(out,title," (",count," samples, median / p95 ms)\n");
    var column: f32[>..] = [];
    for j in first..width {
        if j == end { break; }
        column.clear();
        for i in count {
            let value = rows[i*width+j];
            if value >= 0.0 { column.push(value); }
        }
        if column.len == 0 { continue; }
        sort(column);
        if column[column.len-1] == 0.0 { continue; }
        let name = names[j];
        format(out,"  ",name);
        for _ in name.len..19 { out.push(' '); }
        phase_ms(out,column[column.len/2],1000);
        out.append(" / ");
        phase_ms(out,column[column.len-1-column.len/20],1000);
        out.push('\n');
    }
}

fn breakdown(p: const FrameProfile&, timing: const GpuTiming&) {
    var out: u8[>..] = [];
    profile_table(out,"Frame",p.samples,FRAME_NAMES[..],DEVTOOLS_FRAME_GUEST,DEVTOOLS_FRAME_PACKET);
    profile_table(out,"Submission",p.submissions,SUBMISSION_NAMES[..]);
    if timing.detail {
        if p.gpu.len == 0 { out.append("GPU: no fresh timestamps available\n"); }
        else {
            if p.gpu[G_SHADOW_MS] < 0.0 { out.append("GPU timestamps unavailable. Total measures completion wait.\n"); }
            profile_table(out,"GPU",p.gpu,GPU_NAMES[..]);
        }
        out.append("GPU work overlaps the host. Queue submit can include waiting for the GPU.\n");
    }
    write_stderr(out);
}

fn sample_frame(p: FrameProfile&, number: i64, phases: const f32[:], bytes: i64, overlap: bool,
                stats: const DrawStats&, timing: const GpuTiming&, layout: const PacketLayout&, queued: bool) -> bool {
    let now = clock_ns();
    if p.log {
        var line = str("frame ",number,":");
        for j in DEVTOOLS_FRAME_GUEST..DEVTOOLS_FRAME_TOTAL+1 {
            format(line," ",FRAME_NAMES[j]," ");
            phase_ms(line,phases[j],1000);
        }
        let texels = layout.fields_lanes-layout.fields_count*FIELD_FLOATS;
        format(line," ms uploads ",stats.instance_bytes," ",stats.instance_writes,
               " fields ",stats.field_bytes," ",stats.field_writes," ",texels,"\n");
        write_stderr(line);
        if !queued && stats.boundaries[0] != 0 { submission_log(number,stats); }
    }
    if p.wanted < 0 { return false; }
    if number > p.warmup {
        let elapsed = if p.previous == 0 { 0 } else { now-p.previous };
        p.samples.push((elapsed/1000000.0) as! f32);
        p.samples.append(phases[DEVTOOLS_FRAME_GUEST..DEVTOOLS_FRAME_TOTAL+1]);
        p.samples.push(bytes as f32);
        if !queued && stats.boundaries[0] != 0 {
            let values = submission_times(stats);
            p.submissions.append(values[..]);
        }
        // Asynchronous readback can return the same values for several frames.
        let warm = timing.previous_picture && number == p.warmup+1;
        if timing.detail && !warm && timing.fresh && timing.frames != p.last_gpu && timing.ms[G_TOTAL_MS] >= 0.0 {
            p.gpu.append(timing.ms[..]);
        }
    }
    p.last_gpu = timing.frames;
    p.previous = now;
    if p.samples.len/SAMPLE_WIDTH < p.wanted { return false; }
    frame_medians(p,overlap);
    breakdown(p,timing);
    return true;
}
