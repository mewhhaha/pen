// Optional browser qualification mirrors the public canvas attributes of
// the web host. Avoid hashing packets or retaining events in normal play.
import std;
import packets;
import protocol;

extern fn page_rejection(message: const u8[:]) = "pen_rejection";
extern fn page_note(message: const u8[:]) = "pen_note";
extern fn page_qualify() -> bool = "pen_qualify";
extern fn page_events(data: const u8[:]) = "pen_events";
extern fn page_drawn(frame: i64, packet: u64, quality: const u8[:]) = "pen_drawn";

const EVENT_HISTORY: i64 = 512;

root struct PageHooks {
    enabled: bool = false,
    events: f32[>..] = [],
    request: f32[>..] = [],
    reply: f32[>..] = [],
    cursor: i64 = 0,
}

fn page_ran(h: PageHooks&, input: const f32[:]) {
    if !h.enabled { return; }
    var changed = false;
    for i in input[3] as i64 {
        let start = FRAME_HEADER_FLOATS+i*EVENT_FLOATS;
        let ev = input[start..start+EVENT_FLOATS];
        let tag = ev[0];
        if tag == EV_ASSET_CHANGED as f32 || tag == EV_SERVICE_ANSWER as f32 || tag == EV_SERVICE_DATA as f32 { continue; }
        if h.events.len < EVENT_HISTORY*EVENT_FLOATS { h.events.append(ev); }
        else {
            for j in EVENT_FLOATS { h.events[h.cursor+j] = ev[j]; }
            h.cursor = (h.cursor+EVENT_FLOATS)%h.events.len;
        }
        changed = true;
    }
    if !changed { return; }
    var data: u8[>..] = [];
    data.push('[');
    for i in h.events.len/EVENT_FLOATS {
        if i > 0 { data.push(','); }
        let start = (h.cursor+i*EVENT_FLOATS)%h.events.len;
        let e = h.events[start..start+EVENT_FLOATS];
        format(data,"[",e[0],",",e[1],",",e[2],",",e[3],",",e[4],"]");
    }
    data.push(']');
    page_events(data);
}

fn page_quality(p: const f32[:]) -> u8[>..] {
    let msaa = if p[HDR_QUALITY_MSAA] == 4.0 { 4 } else { 1 };
    let scale = p[HDR_QUALITY_SCALE];
    let quality = str("msaa=",msaa," scale=",scale);
    return quality;
}

// DOM qualification commands enter the same numeric service path as
// the console guest. Only the optional browser harness supplies them.
extern fn page_request(lanes: f32[:]) -> i32 = "pen_devtools_request";
extern fn page_reply(lanes: const f32[:]) = "pen_devtools_reply";

fn page_command(h: PageHooks&) -> bool {
    let n = page_request(h.request[..0]) as i64;
    if n < 6 || n > MAX_SERVICE_DATA+6 { return false; }
    h.request.resize(n+2,0.0);
    h.request[0] = 1.0;
    h.request[1] = SERVICE_DEVTOOLS as f32;
    return page_request(h.request[2..]) as i64 == n;
}
