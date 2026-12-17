import std;

// The largest developer tools message includes its count and header.
const PENDING_PAGE: i64 = 65536+68;
const PENDING_BANK: i64 = 512;

struct PendingFrame {
    page: i64 = -1,
    size: i64 = 0,
}

// Allocate only for incomplete messages. Separate banks keep each
// backing array within a Direct Wasm data region at maximum occupancy.
root struct PendingFrames {
    slots: PendingFrame[>..] = [],
    free: i64[>..] = [],
    low: u8[>..] = [],
    high: u8[>..] = [],
    next: i64 = 0,
}

fn pending_drop(pool: PendingFrames&,id: i64) {
    let entry = pool.slots[id];
    if entry.page >= 0 { pool.free.push(entry.page); pool.slots[id] = PendingFrame {}; }
}

fn pending_load(pool: PendingFrames&,id: i64,out: u8[>..]&) {
    let entry = pool.slots[id];
    if entry.page < 0 { return; }
    let base = (entry.page%PENDING_BANK)*PENDING_PAGE;
    if entry.page < PENDING_BANK { out.append(pool.low[base..base+entry.size]); }
    else { out.append(pool.high[base..base+entry.size]); }
    pending_drop(pool,id);
}

fn pending_append(pool: PendingFrames&,id: i64,data: const u8[:]) {
    var entry = pool.slots[id];
    if entry.page < 0 {
        if pool.free.len > 0 {
            entry.page = pool.free[pool.free.len-1];
            pool.free.resize(pool.free.len-1,0);
        } else { entry.page = pool.next; pool.next += 1; }
    }
    let base = (entry.page%PENDING_BANK)*PENDING_PAGE;
    let at = base+entry.size;
    if entry.page < PENDING_BANK {
        if pool.low.len < at+data.len { pool.low.resize(base+PENDING_PAGE,0); }
        copy_from(pool.low[at..at+data.len],data);
    } else {
        if pool.high.len < at+data.len { pool.high.resize(base+PENDING_PAGE,0); }
        copy_from(pool.high[at..at+data.len],data);
    }
    entry.size += data.len;
    pool.slots[id] = entry;
}
