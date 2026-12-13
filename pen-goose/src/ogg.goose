// Seekable Ogg Opus for a browser codec that accepts complete files.
// Keep compressed pages in Goose. A range forms an independent logical
// stream with the original headers, decoder history and corrected timestamps.
import std;
import binary;
import window_wire;

struct OggPage {
    at: i64 = 0, payload: i64 = 0, end: i64 = 0,
    serial: u32 = 0, granule: i64 = 0, flags: u8 = 0,
}

fn ogg_page(raw: const u8[:], at: i64) -> OggPage {
    if at+27 > raw.len || raw[at..at+4] != "OggS" || raw[at+4] != 0 { return OggPage {}; }
    let body = at+27+(raw[at+26] as i64);
    if body > raw.len { return OggPage {}; }
    var end = body;
    for n in raw[at+27..body] { end += n; }
    if end > raw.len { return OggPage {}; }
    return OggPage { at,body,end,binary::u32le(raw,at+14),binary::u64le(raw,at+6) as! i64,raw[at+5] };
}

struct OpusLink {
    begin: i64 = 0, first: i64 = 0, end: i64 = 0,
    channels: i64 = 0, skip: i64 = 0, frames: i64 = 0, headers: i64 = 0,
}

fn ogg_link(raw: const u8[:], start: i64) -> OpusLink {
    let bad = OpusLink {};
    let id = ogg_page(raw,start);
    if id.payload+19 > id.end || (id.flags&2) == 0 || raw[id.payload..id.payload+8] != "OpusHead" { return bad; }
    var link = OpusLink { begin: start, channels: raw[id.payload+9] as i64,
                          skip: binary::u16le(raw,id.payload+10) as i64, headers: 1 };
    if link.channels < 1 { return bad; }
    var at = id.end;
    while at < raw.len {
        let page = ogg_page(raw,at);
        if page.end == 0 || page.serial != id.serial { return bad; }
        if link.first == 0 {
            link.headers += 1;
            if page.payload > at+27 && raw[page.payload-1] != 255 { link.first = page.end; }
        }
        if (page.flags&4) != 0 {
            if link.first == 0 || link.first >= page.end || page.granule <= link.skip ||
               page.granule-link.skip > MAX_OPUS_FRAMES { return bad; }
            link.end = page.end;
            link.frames = page.granule-link.skip;
            return link;
        }
        at = page.end;
    }
    return bad;
}

fn ogg_length(raw: const u8[:]) -> i64, bool {
    var at: i64 = 0; var frames: i64 = 0;
    var mono = true;
    while at < raw.len {
        let link = ogg_link(raw,at);
        if link.end == 0 || frames+link.frames > MAX_OPUS_FRAMES { return 0,false; }
        if link.channels != 1 { mono = false; }
        frames += link.frames;
        at = link.end;
    }
    return frames,mono;
}

fn ogg_stamp(data: u8[:], n: u64) {
    var value = n;
    for &b in data { b = value as! u8; value >>= 8; }
}

fn ogg_checksum(page: u8[:]) {
    // Ogg uses an unreflected CRC with an initial value of zero.
    ogg_stamp(page[22..26],0);
    var crc: u32 = 0;
    for byte in page {
        crc ^= (byte as u32)<<24;
        for _ in 8 {
            if (crc&0x80000000) != 0 { crc = (crc<<1)^0x04c11db7; }
            else { crc <<= 1; }
        }
    }
    ogg_stamp(page[22..26],crc);
}

fn ogg_range(raw: const u8[:], link: const OpusLink&, start: i64, frames: i64,
             out: u8[>..]&) -> i64 {
    out.clear();
    if link.frames <= STREAM_THRESHOLD { out.append(raw[link.begin..link.end]); return start; }
    var first = link.first;
    var base: i64 = 0;
    var last = link.end;
    var at = first;
    while at < link.end {
        let page = ogg_page(raw,at);
        if page.end == 0 { return -1; }
        // Split only after a completed packet, never at a continuation.
        if page.granule > 0 && page.payload > at+27 && raw[page.payload-1] < 255 {
            if page.granule+24000 <= start && page.end < link.end {
                first = page.end;
                base = page.granule;
            }
            if page.granule >= start+frames+link.skip { last = page.end; break; }
        }
        at = page.end;
    }
    out.append(raw[link.begin..link.first]);
    var sequence = link.headers;
    at = first;
    while at < last {
        let page = ogg_page(raw,at);
        if page.end == 0 { return -1; }
        let pos = out.len;
        out.append(raw[at..page.end]);
        if page.end == last { out[pos+5] |= 4; }
        if page.granule >= 0 {
            if page.granule < base { return -1; }
            ogg_stamp(out[pos+6..pos+14],(page.granule-base) as u64);
        }
        ogg_stamp(out[pos+18..pos+22],sequence as u64);
        ogg_checksum(out[pos..]);
        sequence += 1;
        at = page.end;
    }
    return start-base;
}

fn decode_ogg<Decode>(raw: const u8[:], start: i64, samples: f32[:]) -> bool {
    var segment: u8[>..] = [];
    var at: i64 = 0; var reached: i64 = 0; var written: i64 = 0;
    while at < raw.len && written < samples.len {
        let link = ogg_link(raw,at);
        if link.end == 0 { return false; }
        if start < reached+link.frames {
            let from = if start < reached { 0 } else { start-reached };
            let n = (samples.len-written)/2;
            let take = if from+n > link.frames { link.frames-from } else { n };
            let offset = ogg_range(raw,link,from,take,segment);
            if offset < 0 || !Decode(segment[..],offset,samples[written..written+take*2]) { return false; }
            written += take*2;
        }
        at = link.end;
        reached += link.frames;
    }
    return written == samples.len;
}
