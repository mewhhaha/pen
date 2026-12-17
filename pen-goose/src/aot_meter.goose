// While a callback holds the guest, use wtime's active-call accessor.
// After a trap, the worker can read the same counters on the idle instance.
import aot_wire;
import std;
import binary;
import aot_io;

extern "./guest.so" {
    fn wtime_aot_active_get_global(call: u64, name: const u8&, len: i64, value: u64&, kind: u8&) -> i32;
    fn wtime_aot_get_global(handle: u64, name: const u8&, len: i64, value: u64&, kind: u8&) -> i32;
}

fn trace_counters(handle: u64, phase: u32, active: bool) -> bool {
    var words: u32[5] = [phase,0,0,0,0];
    let names: const u8[:][2] = [TRACE_BYTES,TRACE_ALLOCATIONS];
    for key,i in names {
        var bits: u64 = 0;
        var kind: u8 = 0;
        let rc = if active { wtime_aot_active_get_global(handle,key[0],key.len,bits,kind) }
                 else { wtime_aot_get_global(handle,key[0],key.len,bits,kind) };
        if rc != 0 || kind != 1 { return false; }
        words[1+2*i] = (bits&0xffffffff) as u32;
        words[2+2*i] = (bits>>32) as u32;
    }
    return write_words(1,words[0],20) == 20;
}

// The instance is stopped. Copy the private globals before the worker
// releases it. Looking up an absent key on an ordinary module is harmless.
fn debug_read(handle: u64, key: const u8[:]) -> u64 {
    var bits: u64 = 0;
    var kind: u8 = 0;
    if wtime_aot_get_global(handle,key[0],key.len,bits,kind) != 0 || kind != 1 { return 0; }
    return bits;
}

fn debug_stack(handle: u64, frames: u64[>..]&) {
    let current = debug_read(handle,AOT_DEBUG_SITE);
    if current == 0 { return; }
    let depth = debug_read(handle,AOT_DEBUG_DEPTH);
    frames.push(current);
    // Statically bounded calls are always the innermost part of the stack.
    for i in AOT_DIRECT_LEVELS {
        let caller = debug_read(handle,str(AOT_DEBUG_PREFIX,AOT_FRAME_COUNT+i));
        if caller != 0 && caller != current { frames.push(caller); }
    }
    for i in AOT_FRAME_COUNT {
        if frames.len > AOT_FRAME_COUNT { break; }
        if i as u64 >= depth { break; }
        let index = (depth-(i as u64))%(AOT_FRAME_COUNT as u64);
        let caller = debug_read(handle,str(AOT_DEBUG_PREFIX,index));
        // A failed indirect call never entered a target function.
        if caller == 0 { break; }
        if i != 0 || caller != current { frames.push(caller); }
    }
}

fn debug_report(handle: u64, site: u32, message: u8[>..]&) {
    var frames: u64[>..] = [];
    debug_stack(handle,frames);
    if frames.len == 0 {
        if site == 0 { return; }
        binary::write_u32le(message,AOT_TRAP_SITE);
        binary::write_u32le(message,site);
        return;
    }
    binary::write_u32le(message,AOT_BACKTRACE);
    binary::write_u32le(message,site);
    binary::write_u32le(message,frames.len as u32);
    for frame in frames {
        binary::write_u32le(message,(frame>>32) as! u32);
        binary::write_u32le(message,frame as! u32);
    }
}
