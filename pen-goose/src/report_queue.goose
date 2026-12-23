// Packaged-game reports. Consent is read at the point of use so an
// in-game change applies to the very next request and to the final report.
import std;
import os;
import json;
import json_parse;
import assets;
import protocol;
import packets;
import game_identity;
import version;
import build_label;
import capture_paths;

fn report_open(t: ReportTimings&, game: const u8[:], data: const u8[:], shipping: bool) {
    var config: u8[>..] = [];
    var metadata: u8[>..] = [];
    if !game_identity(game,false,t.name,metadata,config) {
        write_stderr("reports: invalid package configuration\n");
    } else if config.len > 0 { path_join(data,"reports",t.dir); }
    if t.name.len == 0 { t.name.append("game"); }
    if shipping { path_join(data,"crashes",t.crashes); }
    // Native launchers can start the queue worker here, after the player
    // has resolved the platform data directory and excluded replays.
    if shipping && t.dir.len > 0 {
        var channel: u8[>..] = [];
        var setting: u8[>..] = [];
        if env("PEN_REPORTS_PIPE",channel) && channel[..] == "pen:reports" &&
           (!env("PEN_REPORTS",setting) || setting[..] != "off") &&
           is_dir(str(t.dir,"/queue")) && report_consent(t.dir) != 0 &&
           !write_file(channel,str(game,"\0",data)) {
            write_stderr("reports: could not start transport\n");
        }
    }
    var test: u8[>..] = [];
    if env("PEN_CRASH_TEST",test) {
        let n,ok = parse_int(test);
        if ok && n > 0 { t.crash_at = n; }
    }
    if !env("PEN_REPORT_SYSTEM",t.system) { t.system.append("linux"); }
}

fn report_consent(dir: const u8[:]) -> i64 {
    var raw: u8[>..] = [];
    if dir.len == 0 || !read_file(str(dir,"/consent.json"),raw) { return 0; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,err = parse_json(raw,doc,decoded);
    if err.len > 0 || !root || !json_is_obj(root) { return 0; }
    // Like serde, reject duplicate known fields, even if they agree.
    var seen: i64 = 0;
    var mask: i64 = 0;
    var field .= root.first;
    while field {
        let bit = if field.key == "crashes" { 1 } else if field.key == "performance" { 2 } else { 0 };
        if bit != 0 {
            let yes,ok = json::as_bool(field);
            if !ok || (seen&bit) != 0 { return 0; }
            seen |= bit;
            if yes { mask |= bit; }
        }
        field .= field.next;
    }
    return mask;
}

fn report_suffix(name: const u8[:]) -> const u8[:] {
    return if starts_with(name,"crash-") { name[6..] } else { name[12..] };
}

fn report_files(dir: const u8[:], files: u8[>..]&, queue: StrSpan[>..]&, local: bool) {
    if !list_dir(dir,files) { return; }
    var start: i64 = 0;
    for name in split(files,'\n') {
        if (starts_with(name,"crash-") && (!local || ends_with(name,".txt"))) ||
           (!local && starts_with(name,"performance-")) {
            queue.push(StrSpan {start,name.len});
        }
        start += name.len+1;
    }
    sort(queue) { a,b =>
        compare(report_suffix(files[a.start..a.start+a.len]),report_suffix(files[b.start..b.start+b.len])) < 0
    };
}

fn report_answer(dir: const u8[:], op: i64, a: f32) -> i64,f32 {
    if dir.len == 0 { return SERVICE_STATUS_UNAVAILABLE,0.0; }
    if op == REPORTS_OP_CONSENT { return SERVICE_STATUS_OK,report_consent(dir) as f32; }
    if op == REPORTS_OP_SET_CONSENT {
        let mask,valid = whole_nonneg(a);
        if !valid || mask > 3 { return SERVICE_STATUS_FAILED,0.0; }
        let text = str("{\n  \"crashes\": ",(mask&1) != 0,",\n  \"performance\": ",(mask&2) != 0,"\n}\n");
        if !ensure_directory(dir) || !write_file_atomic(str(dir,"/consent.json"),text) {
            return SERVICE_STATUS_FAILED,0.0;
        }
        return SERVICE_STATUS_OK,a;
    }
    if op == REPORTS_OP_QUEUED {
        var files: u8[>..] = [];
        var queue: StrSpan[>..] = [];
        report_files(str(dir,"/queue"),files,queue,false);
        return SERVICE_STATUS_OK,queue.len as f32;
    }
    return SERVICE_STATUS_UNKNOWN,0.0;
}

// Match Pen's quarter-millisecond histogram, including the overflow bin.
root struct ReportTimings {
    dir: u8[>..] = [],
    name: u8[>..] = [],
    crashes: u8[>..] = [],
    system: u8[>..] = [],
    adapter: u8[>..] = [],
    crash_at: i64 = 0,
    started: i64 = 0,
    recent: i64[30] = [0;30],
    count: i64 = 0,
    worst_us: i64 = 0,
    buckets: i64[>..] = [],
}

fn report_frame(t: ReportTimings&, ns: i64) {
    if t.buckets.len == 0 { t.buckets.resize(1001,0); }
    let us = max(0,ns/1000);
    t.buckets[min(1000,us/250)] += 1;
    t.recent[t.count%30] = us;
    t.count += 1;
    t.worst_us = max(t.worst_us,us);
}

fn report_percentile(t: const ReportTimings&, percent: i64) -> f64 {
    var needed = (t.count*percent+99)/100;
    for count,i in t.buckets {
        needed -= count;
        if needed <= 0 { return min((i+0.5)/4.0,t.worst_us/1000.0); }
    }
    return 0.0;
}

fn report_enqueue(dir: const u8[:], bytes: const u8[:], crash: bool) -> bool {
    let path = str(dir,"/queue");
    if !ensure_directory(path) { return false; }
    var name: u8[>..] = [];
    let stamp = str(time_ns());
    format(name,path,if crash { "/crash-" } else { "/performance-" });
    for _ in max(0,20-stamp.len) { name.push('0'); }
    format(name,stamp,"-",random_seed()&0xffffffff,if crash { ".txt" } else { ".json" });
    var home: u8[>..] = [];
    var safe: u8[>..] = [];
    if env("HOME",home) && home.len > 1 {
        var i: i64 = 0;
        while i < bytes.len {
            if starts_with(bytes[i..],home) { safe.push('~'); i += home.len; }
            else { safe.push(bytes[i]); i += 1; }
        }
    }
    if !write_file_atomic(name,if safe.len != 0 { safe[..] } else { bytes }) { return false; }
    report_prune(path,false);
    return true;
}

fn report_prune(path: const u8[:], local: bool) {
    var files: u8[>..] = [];
    var queue: StrSpan[>..] = [];
    report_files(path,files,queue,local);
    for i in max(0,queue.len-20) {
        let span = queue[i];
        let _ = delete_file(str(path,"/",files[span.start..span.start+span.len]));
    }
}

fn report_performance(t: const ReportTimings&) {
    var bytes: u8[>..] = [];
    bytes.append("{\"game\":"); json::format_string(bytes,t.name);
    format(bytes,",\"pen\":\"",PEN_VERSION,"\",\"system\":");
    json::format_string(bytes,t.system);
    bytes.append(",\"gpu\":");
    if t.adapter.len > 0 { json::format_string(bytes,t.adapter); }
    else { bytes.append("null"); }
    format(bytes,",\"frames\":",t.count,",\"frame_ms\":{\"median\":",report_percentile(t,50),
           ",\"p95\":",report_percentile(t,95),",\"p99\":",report_percentile(t,99),
           ",\"worst\":",t.worst_us/1000.0,"}}");
    if !report_enqueue(t.dir,bytes,false) { write_stderr("reports: could not queue performance report\n"); }
}

// The shipping player has no console on some installations. Leave a local
// diagnostic even if the package does not accept reports. Only the copy
// intended for the developer needs permission from the player.
// Only a local, explicitly requested bug report includes the command line.
fn report_about(t: const ReportTimings&, text: u8[>..]&, command: bool) {
    format(text,"pen ",PEN_VERSION);
    let label = pen_build();
    if label[0] == '1' { format(text," ",label[1..]); }
    format(text," (Goose, wtime-aot)\nsystem: ",t.system);
    if command {
        text.append("\ncommand:");
        for i in arg_count() {
            text.push(' ');
            arg(i,text);
        }
    }
    format(text,"\nGPU: ",
           if t.adapter.len > 0 { t.adapter[..] } else { "none opened" },"\n");
    let retained = min(t.count,30);
    format(text,"frames: ",t.count,"; the last ",retained," took (ms, oldest first):");
    for i in retained {
        let tenths = (t.recent[(t.count-retained+i)%30]+50)/100;
        format(text," ",tenths/10,".",tenths%10);
    }
}

fn report_stopped(t: const ReportTimings&, reason: const u8[:], diagnostic: bool) {
    let now = capture_stamp(time_ns()/1000000);
    let stamp = str(now[..8],"T",now[9..15],"Z");
    let file = str(t.crashes,"/crash-",stamp,"-",random_seed()&0xffffffff,".txt");
    let message = if reason.len > 0 { reason } else { "player could not complete the session" };
    var first = 0;
    while first < message.len && message[first] != '\n' { first += 1; }
    var text: u8[>..] = [];
    format(text,t.name,if diagnostic { " crashed: " } else { " stopped: " },message[..first],
           "\non thread main, ",now[..4],"-",now[4..6],"-",now[6..8],"T",now[9..11],":",now[11..13],":",now[13..15],"Z\n");
    report_about(t,text,false);
    format(text,"\n\nerror:\n",message,"\n");
    if !ensure_directory(t.crashes) || !write_file_atomic(file,text) {
        write_stderr("could not write local crash report\n"); return;
    }
    write_stderr(str("A report is in ",file,"\n"));
    report_prune(t.crashes,true);
    if (report_consent(t.dir)&1) != 0 && !report_enqueue(t.dir,text,true) {
        write_stderr("reports: could not queue crash report\n");
    }
}
