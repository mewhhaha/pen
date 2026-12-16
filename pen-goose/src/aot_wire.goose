// The launcher's private directory holds one compiled library per live
// guest. A restore starts a fresh process against the same library.
const AOT_SQUID: i64 = 1;
const AOT_OWNERSHIP: i64 = 2;
const AOT_FINISH: i64 = 4;
const AOT_RESET: i64 = 8;
const AOT_PEN_RESET: i64 = 16;
const AOT_TRAPS: i64 = 32;
const AOT_SYSTEMS: i64 = 64;
const AOT_METERED: i64 = 128;
const TRACE_BYTES: const u8[:] = "pen:trace_bytes";
const TRACE_ALLOCATIONS: const u8[:] = "pen:trace_allocations";
// Sent before the launcher's failure word if a compiled game cannot
// run on this CPU. wtime's library protocol v1 assigns trap 22 to ISA.
const AOT_UNSUPPORTED_CPU: u32 = 0xfffffff8;
// Private tracing messages precede a normal guest reply. The resume
// message excludes the host's reply array from the span being opened.
const AOT_RESUMED: u32 = 0xfffffff9;
const AOT_YIELDED: u32 = 0xfffffffa;
const AOT_CANCEL: u32 = 0xfffffffb;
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
    tracing: bool = false,
    metered: bool = false,
    busy: u32 = 0,
    stopped: u32 = 0,
}

// A mapped trap sends the Squid trap site and innermost-first
// (function, offset) pairs before the normal worker failure word.
const AOT_BACKTRACE: u32 = 0xfffffff7;
const AOT_FRAME_COUNT: i64 = 64;
const AOT_DIRECT_LEVELS: i64 = 4;
const AOT_DEBUG_GLOBALS: i64 = AOT_FRAME_COUNT + AOT_DIRECT_LEVELS + 2;
const AOT_DEBUG_PREFIX: const u8[:] = "pen:debug:";
const AOT_DEBUG_DEPTH: const u8[:] = "pen:debug:depth";
const AOT_DEBUG_SITE: const u8[:] = "pen:debug:site";
