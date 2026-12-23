// An isolated player invocation owns the queue snapshot. The launcher's
// curl process receives bytes, never access to a report path.
import std;
import os;
import json;
import json_parse;
import game_identity;
import launcher;
import protocol;
import report_queue;

fn report_filename(file: const u8[:], crash: bool) -> bool {
    let suffix = report_suffix(file);
    let ext = if crash { ".txt" } else { ".json" };
    if suffix.len < 22+ext.len || !ends_with(suffix,ext) || suffix[20] != '-' { return false; }
    for c,i in suffix[..suffix.len-ext.len] {
        if i != 20 && (c < '0' || c > '9') { return false; }
    }
    return true;
}

fn deliver_reports(game: const u8[:], data: const u8[:]) {
    var name: u8[>..] = [];
    var metadata: u8[>..] = [];
    var config: u8[>..] = [];
    if !game_identity(game,false,name,metadata,config) || config.len == 0 { return; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(config,doc,decoded);
    let endpoint,ok = json::as_string(json::member(root,"endpoint"));
    if !ok { return; }
    let dir = str(data,"/reports");
    let consent = report_consent(dir);
    if consent == 0 { return; }
    let path = str(dir,"/queue");
    var files: u8[>..] = [];
    var queue: StrSpan[>..] = [];
    report_files(path,files,queue,false);

    // Begin play only once we know which reports predate this session.
    pipe_field("ready");
    if child_reply() != 0 { return; }
    for span in queue {
        let file = files[span.start..span.start+span.len];
        let crash = starts_with(file,"crash-");
        let bit = if crash { 1 } else { 2 };
        if (consent&bit) == 0 || !report_filename(file,crash) { continue; }
        let source = str(path,"/",file);
        var body: u8[>..] = [];
        if !read_file(source,body) || body.len == 0 || contains(body,0) { continue; }
        if (report_consent(dir)&bit) == 0 { continue; }
        pipe_field(if crash { "crash" } else { "performance" });
        pipe_field(name);
        pipe_field(endpoint);
        pipe_field(body);
        if child_reply() != 0 || !delete_file(source) {
            write_stderr("reports: delivery stopped, remaining reports wait for the next start\n");
            return;
        }
    }
}
