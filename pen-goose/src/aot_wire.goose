// The launcher's private directory holds one compiled library per live
// guest. A restore starts a fresh process against the same library.
const AOT_SQUID: i64 = 1;
const AOT_OWNERSHIP: i64 = 2;
const AOT_FINISH: i64 = 4;
const AOT_RESET: i64 = 8;
const AOT_PEN_RESET: i64 = 16;
const AOT_FAILED: u32 = 0xffffffff;

struct AotExchange {
    capability: u64,
    busy: u32 = 0,
    stopped: u32 = 0,
}
