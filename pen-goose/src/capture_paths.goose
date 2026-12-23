// Paths for unnamed developer captures use the same UTC stamps as Pen.
// Named files stay outside the automatic retention policy.
import std;
import os;
import assets;
import protocol;
import text_util;

fn capture_stamp(millis: i64) -> u8[>..] {
    // Convert days since the Unix epoch to a civil date in March-based
    // 400-year cycles (Howard Hinnant's civil_from_days).
    let seconds = millis/1000;
    let days = seconds/86400+719468;
    let d = days%146097;
    let y = (d-d/1460+d/36524-d/146096)/365;
    let doy = d-(365*y+y/4-y/100);
    let shifted = (5*doy+2)/153;
    let day = doy-(153*shifted+2)/5+1;
    let month = if shifted < 10 { shifted+3 } else { shifted-9 };
    let year = y+days/146097*400+(if month <= 2 { 1 } else { 0 });
    let date = year*10000+month*100+day;
    let time = seconds/3600%24*10000+seconds/60%60*100+seconds%60;
    let clock = str(1000000+time);
    let part = str(1000+millis%1000);
    let stamp = str(date,"-",clock[1..],"-",part[1..]);
    return stamp;
}

fn capture_prune(dir: const u8[:], suffix: const u8[:]) {
    var files: u8[>..] = [];
    if !list_dir(dir,files) { return; }
    var dated: StrSpan[>..] = [];
    var start: i64 = 0;
    for name in split(files,'\n') {
        let at = start;
        start += name.len+1;
        if name.len <= suffix.len || !ends_with(name,suffix) { continue; }
        var stamped = true;
        for c in name[..name.len-suffix.len] {
            if c != '-' && (c < '0' || c > '9') { stamped = false; break; }
        }
        if stamped && file_exists(str(dir,"/",name)) { dated.push(StrSpan {at,name.len}); }
    }
    if dated.len <= 50 { return; }
    sort(dated) { a,b => compare(files[a.start..a.start+a.len],files[b.start..b.start+b.len]) < 0 };
    for key in dated[..dated.len-50] {
        let _ = delete_file(str(dir,"/",files[key.start..key.start+key.len]));
    }
}

fn capture_path(project: const u8[:], recording: bool, values: const f32[:], out: u8[>..]&) -> bool {
    if values.len > 0 {
        for v in values { if v == 0.0 { return false; } }
        codepoints_to_utf8(values,out);
        return out.len > 0 && !is_dir(out) && ensure_directory(path_dir(out));
    }
    let dir = str(project,if recording { "/.pen/recordings" } else { "/.pen/shots" });
    return automatic_path(dir,if recording { ".penrec" } else { ".png" },out);
}

fn automatic_path(dir: const u8[:], suffix: const u8[:], out: u8[>..]&) -> bool {
    if !ensure_directory(dir) { return false; }
    let stamp = capture_stamp(max(0,time_ns()/1000000));
    format(out,dir,"/",stamp,suffix);
    var n: i64 = 1;
    while file_exists(out) || is_dir(out) {
        n += 1;
        out.clear();
        format(out,dir,"/",stamp,"-",n,suffix);
    }
    return true;
}
