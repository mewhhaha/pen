// Compiler messages precede the first session. Keep them on the same
// serial number sequence as the game and the developer tools.
import std;
import protocol;

struct BuildReport {
    elapsed_ns: i64 = -1,
    changed: bool = false,
}

const LOG_KEEP: i64 = 2000;
const LOG_VALUES: i64 = 12000;

struct DevLine {
    offset: i64 = 0,
    size: i64 = 0,
    source: f32 = 0.0,
    error: bool = false,
}

root struct DevLog {
    next: i64 = 0,
    lines: DevLine[LOG_KEEP] = [DevLine {};LOG_KEEP],
    text: u8[>..] = [],
}

var process_log = DevLog {};

fn log_keep(log: DevLog&,source: f32,msg: const u8[:],error: bool) {
    // Drop the oldest line by reusing its slot. Compact the byte pool
    // when at least half the allocation can be reclaimed.
    let slot = log.next % LOG_KEEP;
    let first = log.lines[slot].offset;
    if log.next >= LOG_KEEP && first > 0 && first >= log.text.len/2 {
        let n = log.text.len-first;
        copy_from(log.text[..n],log.text[first..]);
        log.text.resize(n,0);
        for k in LOG_KEEP { log.lines[k].offset -= first; }
    }

    // Only stderr sees terminal colours. Keep UTF-8 so a report can
    // include more than a single page of text from a long diagnostic.
    let start = log.text.len;
    var i: i64 = 0;
    while i < msg.len {
        let c = msg[i];
        i += 1;
        if c != 27 { log.text.push(c); continue; }
        if i >= msg.len { break; }
        let bracket = msg[i];
        i += 1;
        if bracket == '[' {
            while i < msg.len {
                let b = msg[i];
                i += 1;
                if (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') { break; }
            }
        } else {
            while i < msg.len && (msg[i]&0xc0) == 0x80 { i += 1; }
        }
    }
    log.lines[slot] = DevLine {start,log.text.len-start,source,error};
    log.next += 1;
}

fn log_recent(log: const DevLog&,out: u8[>..]&) {
    for n in max(0,log.next-LOG_KEEP)..log.next {
        let line = log.lines[n%LOG_KEEP];
        out.append(log.text[line.offset..line.offset+line.size]);
        out.push('\n');
    }
}

// Stop at a whole line. A client starts its next request at the first
// serial that did not fit. Only a line longer than a full page is cut.
fn log_answer(log: const DevLog&,index: i64,reply: f32[>..]&) {
    var next = max(max(0,index),log.next-LOG_KEEP);
    let begin = reply.len;
    var codes: f32[>..] = [];
    while next < log.next {
        let line = log.lines[next%LOG_KEEP];
        codes.clear();
        let size = min(line.size,4*(LOG_VALUES-3));
        utf8_to_codepoints(log.text[line.offset..line.offset+size],codes);
        let count = min(LOG_VALUES-3,codes.len);
        if reply.len-begin+3+count > LOG_VALUES { break; }
        reply.push(line.source);
        reply.push(if line.error { 1.0 } else { 0.0 });
        reply.push(count as f32);
        reply.append(codes[..count]);
        next += 1;
    }
    reply[2] = next as f32;
}
