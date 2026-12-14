// The launcher's private directory holds one compiled library per live
// guest. A restore starts a fresh process against the same library.
const AOT_SQUID: i64 = 1;
const AOT_OWNERSHIP: i64 = 2;
const AOT_FINISH: i64 = 4;
const AOT_RESET: i64 = 8;
const AOT_PEN_RESET: i64 = 16;
const AOT_TRAPS: i64 = 32;
// The high bits of the launch flags carry the per-turn deadline.
const AOT_DEADLINE: u32 = 0xfffffffc;
// Optional (tag, site ID) before the launcher's ordinary failure word.
const AOT_TRAP_SITE: u32 = 0xfffffffd;
// Outside the valid packet length range. Ask the suspended callback for
// memory size and selected global values without resuming the guest.
const AOT_PROBE: u32 = 0xfffffffe;
const AOT_FAILED: u32 = 0xffffffff;

struct AotExchange {
    capability: u64,
    imports: u32,
    seconds: u32 = 0,
    busy: u32 = 0,
    stopped: u32 = 0,
}
