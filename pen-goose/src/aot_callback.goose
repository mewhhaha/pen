// Synchronous wtime HostFn. The guest is suspended for the entire call.
// The only data crossing the process boundary are copied numeric packets.
// No address into guest memory is retained across an allocation or return.
import aot_wire;
import aot_meter;

extern "./guest.so" {
    fn wtime_aot_active_mem_data(call: u64, address: u64&, size: u64&);
    fn wtime_aot_active_allocate(call: u64, bytes: u32, result: u32&, trap: u8&) -> i32;
}

extern "libc.so.6" {
    fn copy_from_guest(dst: u32&, src: u64, n: u64) -> u64 = "memcpy";
    fn copy_to_guest(dst: u64, src: const u32&, n: u64) -> u64 = "memcpy";
    fn read_name(fd: i32, dst: u8&, n: u64) -> i64 = "read";
    fn read_size(fd: i32, out: u32&, n: u64) -> i64 = "read";
    fn alarm(seconds: u32) -> u32;
    fn copy_body(dst: u64, src: const u8&, n: u64) -> u64 = "memcpy";
    fn write_packet(fd: i32, src: u64, n: u64) -> i64 = "write";
}

// Read all length-prefixed names before writing so neither end can block
// behind a full reply pipe. No guest code runs while inspecting globals.
fn probe_values(call: u64, fd: i32, capacity: u64) -> bool {
    var count: u32 = 0;
    if read_size(fd,count,4) != 4 || count > 16384 { return false; }
    var values: u32[>..] = [];
    values.push(capacity as! u32);
    var name: u8[>..] = [];
    for _ in count as i64 {
        var size: u32 = 0;
        if read_size(fd,size,4) != 4 || size == 0 || size > 65536 { return false; }
        name.resize(size as i64,0);
        var pos: i64 = 0;
        while pos < name.len {
            let got = read_name(fd,name[pos],(name.len-pos) as u64);
            if got <= 0 { return false; }
            pos += got;
        }
        var bits: u64 = 0;
        var kind: u8 = 0;
        let rc = wtime_aot_active_get_global(call,name[0],name.len,bits,kind);
        values.push(if rc == 0 && kind <= 1 { (bits&0xffffffff) as u32 } else { 0 });
    }
    let bytes = (values.len*4) as u64;
    return write_words(1,values[0],bytes) == bytes as i64;
}

fn receive(call: u64, fd: i32, out: u64&, state: AotExchange&, capacity_before: u64) -> bool {
    var count: u32 = 0;
    if read_size(fd,count,4) != 4 { return false; }
    while count == AOT_PROBE {
        if !probe_values(call,fd,capacity_before) || read_size(fd,count,4) != 4 { return false; }
    }
    if count == AOT_CANCEL { return false; }
    if (count < 2 && !(state.tracing && count == 0)) || count > 0x03ffffff { return false; }
    // Consume the entire request before running the guest allocator.
    // Even if it times out, the launcher can read the next command.
    let bytes = (count+1)*4;
    var body: u8[>..] = [];
    body.resize((bytes as i64)-4,0);
    var at: i64 = 0;
    while at < body.len {
        let n = read_name(fd,body[at],(body.len-at) as u64);
        if n <= 0 { return false; }
        at += n;
    }
    let _ = alarm(state.seconds);
    var ptr: u32 = 0;
    var trap: u8 = 0;
    if wtime_aot_active_allocate(call,bytes,ptr,trap) != 0 { return false; }
    var base: u64 = 0;
    var capacity: u64 = 0;
    wtime_aot_active_mem_data(call,base,capacity);
    if base == 0 || ptr < 4 || ptr%4 != 0 || (ptr as u64)+(bytes as u64) > capacity { return false; }
    let address = base+(ptr as u64);
    let _ = copy_to_guest(address,count,4);
    if count > 0 {
        let _ = copy_body(address+4,body[0],body.len as u64);
        var op: u32 = 0;
        let _ = copy_from_guest(op,address+8,4);
        if op == 0 { state.stopped = 1; }
    }
    if state.metered && !trace_counters(call,AOT_RESUMED,true) { return false; }
    out = ptr as u64;
    return true;
}

export fn pen_guest_exchange(state: AotExchange&, call: u64, index: u32, cap: u64, arg: u64, out: u64&) -> i32 {
    if index >= state.imports || cap != state.capability || state.busy != 0 || state.stopped != 0 { return 1; }
    // Nothing in the host, including a paused console, consumes guest time.
    let _ = alarm(0);
    state.busy = 1;
    var base: u64 = 0;
    var capacity: u64 = 0;
    wtime_aot_active_mem_data(call,base,capacity);
    if base == 0 || arg < 4 || arg > 0xffffffff || arg%4 != 0 || arg+4 > capacity { return 1; }
    var count: u32 = 0;
    let _ = copy_from_guest(count,base+arg,4);
    let bytes = 4+4*(count as u64);
    if arg+bytes > capacity || count == 0 { return 1; }
    if state.metered && !trace_counters(call,AOT_YIELDED,true) { return 1; }
    var at: u64 = 0;
    while at < bytes {
        let n = write_packet(1,base+arg+at,bytes-at);
        if n <= 0 { return 1; }
        at += n as! u64;
    }
    if !receive(call,0,out,state,capacity) { return 1; }
    state.busy = 0;
    return 0;
}
