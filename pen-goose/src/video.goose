// Y4M is indexed once. Frame addresses are relative to the stream, so
// compacting the cache after eviction never invalidates another index.
import std;
import text_util;
import math;

struct VideoStream {
    key: i64,
    width: i64 = 0, height: i64 = 0,
    fps: f64 = 30.0,
    siting: u32 = 0, range: u32 = 0,
    start: i64 = 0, length: i64 = 0,
    first: i64 = 0, count: i64 = 0,
    last_used: i64 = 0, shown: i64 = -1,
    attempts: i64 = 0, retry: i64 = 0,
    planes: u32[3] = [0;3],
    params: u32 = 0, group: u32 = 0,
    output: u32 = 0, view: u32 = 0,
}

struct VideoCache {
    tick: i64 = 0,
    layout: u32 = 0, pipeline: u32 = 0,
}

fn video_number(text: const u8[:]) -> i64 {
    let n,ok = parse_int(text);
    if !ok || n <= 0 || n > 4294967295 { return 0; }
    return n;
}

fn video_index(v: VideoStream&, data: const u8[:], offsets: u32[>..]&) -> bool {
    let end = find(data,"\n");
    if end < 0 || !valid_utf8_bytes(data[..end]) { return false; }
    var cursor: i64 = 0;
    var magic = false;
    while cursor < end {
        if is_space(data[cursor]) { cursor += 1; continue; }
        let start = cursor;
        while cursor < end && !is_space(data[cursor]) { cursor += 1; }
        let tag = data[start..cursor];
        if !magic {
            if tag != "YUV4MPEG2" { return false; }
            magic = true;
        } else if tag[0] == 'W' { v.width = video_number(tag[1..]); }
        else if tag[0] == 'H' { v.height = video_number(tag[1..]); }
        else if tag[0] == 'F' {
            let a,b,ok = split_once(tag[1..],':');
            let n = video_number(a);
            let d = video_number(b);
            if !ok || n == 0 || d == 0 { return false; }
            v.fps = n as f64 / d as f64;
        } else if tag[0] == 'C' {
            if tag == "C420" || tag == "C420jpeg" { v.siting = 0; }
            else if tag == "C420mpeg2" { v.siting = 1; }
            else if tag == "C420paldv" { v.siting = 2; }
            else { return false; }
        } else if starts_with(tag,"XCOLORRANGE=") {
            if str_eq_ci(tag[12..],"FULL") { v.range = 1; }
            if str_eq_ci(tag[12..],"LIMITED") { v.range = 0; }
        }
    }
    if v.width < 2 || v.height < 2 || v.width > 8192 || v.height > 8192 ||
       (v.width&1) != 0 || (v.height&1) != 0 { return false; }
    let stride = v.width*v.height*3/2;
    v.first = offsets.len;
    cursor = end+1;
    while cursor < data.len {
        let n = find(data[cursor..],"\n");
        if n < 0 { return false; }
        let line = data[cursor..cursor+n];
        if (line != "FRAME" && line != "FRAME\r" && !starts_with(line,"FRAME ")) ||
           !valid_utf8_bytes(line) { return false; }
        cursor += n+1;
        if cursor+stride > data.len { return false; }
        offsets.push(cursor as u32);
        cursor += stride;
    }
    v.count = offsets.len-v.first;
    v.length = data.len;
    return v.count > 0;
}

// Guest time is absolute. A seek while paused still changes the image.
// Wrap before rounding so a fractional frame rate stays in phase.
fn video_seek(v: const VideoStream&, time: f64, speed: f64, looping: bool) -> i64 {
    let t0 = if is_finite(time) { max(time,0.0) } else { 0.0 };
    let elapsed = t0 * (if is_finite(speed) && speed > 0.0 { speed } else { 1.0 });
    let duration = v.count as f64 / v.fps;
    if !looping && elapsed >= duration { return v.count-1; }
    let t = if looping { elapsed % duration } else { elapsed };
    return min(v.count-1,floor(t*v.fps) as i64);
}
