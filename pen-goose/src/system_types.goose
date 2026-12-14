import protocol;

// The live page is a frozen copy of one window. The optional timeline
// keeps independent lifetime counts after the event limit is reached.
struct SystemTotal {
    calls: i64 = 0,
    ns: i64 = 0,
    peak: i64 = 0,
    bytes: i64 = 0,
    allocations: i64 = 0,
    aborted: i64 = 0,
}

struct SystemRow {
    stage: i64,
    id: i64,
    name: StrSpan,
    live: SystemTotal = SystemTotal {},
    total: SystemTotal = SystemTotal {},
}

struct SystemSpan {
    row: i64,
    start: i64,
    bytes: i64,
    allocations: i64,
}

struct SystemClock {
    active: bool = false,
    frame: i64 = 0,
    guest: i64 = 0,
}

// The session owns one capture across restores and code reloads. Each
// guest still has a private stack, frame counter and allocator totals.
root struct SystemCapture {
    enabled: bool = false,
    origin: i64 = 0,
    limit: i64 = 1000000,
    written: i64 = 0,
    dropped: i64 = 0,
    guests: i64 = 0,
    rows: SystemRow[>..] = [],
    page: SystemRow[>..] = [],
    names: u8[>..] = [],
    path: u8[>..] = [],
}
