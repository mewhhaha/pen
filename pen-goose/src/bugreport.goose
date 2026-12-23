// Pen's .penbug files are ustar archives of session data. Only the four
// report members have meaning and only those fixed names may be unpacked.
import std;
import os;
import assets;
import recording;
import sha256;
import dev_log;
import game_identity;
import json;
import json_parse;
import capture_paths;
import report_queue;

struct ReportEntry {
    offset: i64 = 0,
    size: i64 = 0,
}

fn report_name(i: i64) -> const u8[:] {
    if i == 0 { return "report.txt"; }
    if i == 1 { return "log.txt"; }
    if i == 2 { return "recording.penrec"; }
    return "state.bin";
}

fn is_report(raw: const u8[:]) -> bool {
    return raw.len >= 512 && raw[0..10] == "report.txt" && raw[257..262] == "ustar";
}

fn octal_value(field: const u8[:]) -> i64 {
    var value: i64 = 0;
    var digits = false;
    var ended = false;
    for b in field {
        if b == 0 || b == ' ' {
            if digits { ended = true; }
        } else {
            if ended || b < '0' || b > '7' { return -1; }
            digits = true;
            value = value * 8 + (b as i64) - 48;
        }
    }
    return if digits { value } else { -1 };
}

fn tar_sum(header: const u8[:]) -> i64 {
    var total: i64 = 0;
    for byte, i in header {
        total += if i >= 148 && i < 156 { 32 } else { byte as i64 };
    }
    return total;
}

fn read_report(raw: const u8[:], entries: ReportEntry[:]) -> bool {
    if !is_report(raw) { return false; }
    var off: i64 = 0;
    while off + 512 <= raw.len {
        let header = raw[off..off+512];
        if header[0] == 0 {
            for b in header { if b != 0 { return false; } }
            return entries[0].offset != 0;
        }
        if header[257..262] != "ustar" || (header[156] != '0' && header[156] != 0) ||
           header[345] != 0 || octal_value(header[148..156]) != tar_sum(header) {
            return false;
        }
        let size = octal_value(header[124..136]);
        off += 512;
        if size < 0 || size > raw.len - off { return false; }
        var end: i64 = 0;
        while end < 100 && header[end] != 0 { end += 1; }
        var found = false;
        for i in 4 {
            if report_name(i) == header[0..end] {
                if entries[i].offset != 0 { return false; }
                entries[i] = ReportEntry { offset: off, size: size };
                found = true;
            }
        }
        if !found { return false; }
        off += (size + 511) / 512 * 512;
    }
    return false;
}

fn read_replay(raw: const u8[:], rec: RecordingData&, err: u8[>..]&) -> bool {
    if !is_report(raw) { return rec_decode(raw, rec, err); }
    var entries: ReportEntry[4] = [ReportEntry {}; 4];
    if !read_report(raw, entries) { err.append("invalid bug report"); return false; }
    let item = entries[2];
    if item.offset == 0 { err.append("no recording in bug report"); return false; }
    return rec_decode(raw[item.offset..item.offset+item.size], rec, err);
}

fn cmd_report(file: const u8[:], dest: const u8[:]) -> i64 {
    var bytes: u8[>..] = [];
    var entries: ReportEntry[4] = [ReportEntry {}; 4];
    if !read_file(file, bytes) || !read_report(bytes, entries) {
        write_stderr("error: unreadable or invalid Pen bug report\n");
        return 1;
    }
    let summary = entries[0];
    print(trim(bytes[summary.offset..summary.offset+summary.size]));
    let log = entries[1];
    let lines = bytes[log.offset..log.offset+log.size];
    var start: i64 = 0;
    var count: i64 = 0;
    for ch, i in lines {
        if ch == '\n' || i+1 == lines.len { count += 1; }
    }
    let shown = if count > 40 { 40 } else { count };
    print("\nthe log's last ", shown, " of ", count, " lines:");
    var line: i64 = 0;
    for ch, i in lines {
        if ch == '\n' || i+1 == lines.len {
            if line >= count - shown {
                let end = if ch == '\n' { i } else { i+1 };
                print("  ", lines[start..end]);
            }
            line += 1;
            start = i+1;
        }
    }
    let item = entries[2];
    if item.offset != 0 {
        var rec = RecordingData {};
        var err: u8[>..] = [];
        if !rec_decode(bytes[item.offset..item.offset+item.size], rec, err) {
            write_stderr(err); write_stderr("\n"); return 1;
        }
        print("\nits recording: ", rec.frames.len, " frames from a moment of state schema ", rec.schema);
    }
    if dest.len > 0 {
        if !ensure_directory(dest) { write_stderr("cannot create report directory\n"); return 1; }
        var path: u8[>..] = [];
        for part, i in entries {
            if part.offset == 0 { continue; }
            path_join(dest, report_name(i), path);
            if !write_file(path, bytes[part.offset..part.offset+part.size]) {
                write_stderr("could not write report member\n"); return 1;
            }
        }
        print("unpacked into ", dest);
    }
    return 0;
}

fn put_octal(field: u8[:], value: i64) {
    var rest = value;
    for i in field.len - 1 {
        field[field.len - 2 - i] = (48 + rest % 8) as! u8;
        rest /= 8;
    }
}

fn add_member(out: u8[>..]&, index: i64, data: const u8[:], timestamp: i64) {
    let _ = tar_member(out,report_name(index),data,420,timestamp);
}

fn tar_header(out: u8[>..]&, name: const u8[:], size: i64, mode: i64, timestamp: i64) -> bool {
    var header: u8[512] = [0; 512];
    var start: i64 = 0;
    if name.len > 100 {
        for i in min(name.len,156) {
            if name[i] == '/' && name.len-i-1 <= 100 { start = i+1; break; }
        }
        if start == 0 { return false; }
        copy_from(header[345..345+start-1],name[..start-1]);
    }
    copy_from(header[0..name.len-start],name[start..]);
    put_octal(header[100..108], mode);
    put_octal(header[108..116], 0);
    put_octal(header[116..124], 0);
    put_octal(header[124..136], size);
    put_octal(header[136..148], timestamp);
    header[156] = '0';
    for ch, i in "ustar" { header[257+i] = ch; }
    header[263] = '0';
    header[264] = '0';
    let checksum = tar_sum(header);
    put_octal(header[148..155], checksum);
    header[155] = ' ';
    out.append(header);
    return true;
}

fn tar_member(out: u8[>..]&, name: const u8[:], data: const u8[:], mode: i64, timestamp: i64) -> bool {
    if !tar_header(out,name,data.len,mode,timestamp) { return false; }
    out.append(data);
    out.resize((out.len + 511) / 512 * 512, 0);
    return true;
}

fn report_title(dir: const u8[:], checkout: bool, out: u8[>..]&) {
    var name: u8[>..] = [];
    var metadata: u8[>..] = [];
    var unused: u8[>..] = [];
    if !game_identity(dir,checkout,name,metadata,unused) { out.append("Pen"); return; }
    out.append(name);
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(metadata,doc,decoded);
    let title,ok = json::as_string(json::member(root,"title"));
    if ok && title.len > 0 && title != name[..] { format(out," (",title,")"); }
}

fn write_report(path: const u8[:], dir: const u8[:], checkout: bool, metrics: const ReportTimings&,
                messages: const DevLog&, game: const u8[:], hist: const RecordingData&, tl: const Timeline&,
                state: const u8[:], base: i64, position: i64, rejected: i64, hash: u64,
                headless: bool, gpu: bool) -> bool {
    if !ensure_directory(path_dir(path)) { return false; }
    let timestamp = time_ns() / 1000000000;
    var game_hash = fnv1a_init();
    for b in game { game_hash = (game_hash ^ (b as u64)) * 0x100000001b3; }
    let start = history_before(hist,position,HISTORY_SECONDS);
    var first = tl.moments[0];
    for m in tl.moments {
        if m.frame_idx <= start { first = m; }
    }
    var rec: u8[>..] = [];
    rec_encode_from(hist, first.frame_idx, position, tl.states_pool[first.state_start..first.state_start+first.state_len],
                    tl.histories[first.edits.start..first.edits.start+first.edits.len],rec);
    var summary: u8[>..] = [];
    report_title(dir,checkout,summary);
    let utc = capture_stamp(timestamp*1000);
    format(summary," bug report, ",utc[..4],"-",utc[4..6],"-",utc[6..8],"T",utc[9..11],":",utc[11..13],":",utc[13..15],"Z\ngame.wasm ");
    append_hex_u64(summary, game_hash);
    var seconds: f64 = 0.0;
    for i in first.frame_idx..position { seconds += hist.inputs_pool[hist.frames[i].input_start]; }
    let tenths = (seconds*10.0+0.5) as! i64;
    format(summary,", state schema ",hist.schema,", at frame ",base+position,
        "\nrecording.penrec: the last ",position-first.frame_idx," frames (",tenths/10,".",tenths%10,
        " s of game time) replay with pen --replay FILE\nstate.bin: the state at frame ",base+position,
        "\nlog.txt: ",min(LOG_KEEP,messages.next)," messages and renderer diagnostics\n");
    report_about(metrics,summary,true);
    summary.push('\n');
    var log: u8[>..] = [];
    log_recent(messages,log);
    format(log, if headless { "Headless " } else { "Windowed " }, if gpu { "WebGPU" } else { "software" },
           " renderer, rejected frames ", rejected, "\nLast render packet fnv1a=");
    append_hex_u64(log, hash);
    log.push('\n');
    var bytes: u8[>..] = [];
    add_member(bytes, 0, summary, timestamp);
    add_member(bytes, 1, log, timestamp);
    add_member(bytes, 2, rec, timestamp);
    add_member(bytes, 3, state, timestamp);
    bytes.resize(bytes.len + 1024, 0);
    return write_file(path, bytes);
}
