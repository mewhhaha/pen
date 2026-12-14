// While a callback holds the guest, use wtime's active-call accessor.
// After a trap, the worker can read the same counters on the idle instance.
import aot_wire;

extern "./guest.so" {
    fn wtime_aot_active_get_global(call: u64, name: const u8&, len: i64, value: u64&, kind: u8&) -> i32;
    fn wtime_aot_get_global(handle: u64, name: const u8&, len: i64, value: u64&, kind: u8&) -> i32;
}

extern "libc.so.6" {
    fn write_words(fd: i32, src: const u32&, n: u64) -> i64 = "write";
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
