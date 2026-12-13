// Synchronous wtime HostFn. The guest is suspended for the entire call.
// The only data crossing the process boundary are copied numeric packets.
// No address into guest memory is retained across an allocation or return.
import aot_wire;

extern "./guest.so" {
    fn wtime_aot_active_mem_data(call: u64, address: u64&, size: u64&);
    fn wtime_aot_active_allocate(call: u64, bytes: u32, result: u32&, trap: u8&) -> i32;
}

extern "libc.so.6" {
    fn copy_from_guest(dst: u32&, src: u64, n: u64) -> u64 = "memcpy";
    fn copy_to_guest(dst: u64, src: const u32&, n: u64) -> u64 = "memcpy";
    fn read_size(fd: i32, out: u32&, n: u64) -> i64 = "read";
    fn read_body(fd: i32, dst: u64, n: u64) -> i64 = "read";
    fn write_packet(fd: i32, src: u64, n: u64) -> i64 = "write";
}

fn receive(call: u64, fd: i32, out: u64&, state: AotExchange&) -> bool {
    var count: u32 = 0;
    if read_size(fd,count,4) != 4 || count < 2 || count > 0x03ffffff { return false; }
    let bytes = (count+1)*4;
    var ptr: u32 = 0;
    var trap: u8 = 0;
    if wtime_aot_active_allocate(call,bytes,ptr,trap) != 0 { return false; }
    var base: u64 = 0;
    var capacity: u64 = 0;
    wtime_aot_active_mem_data(call,base,capacity);
    if base == 0 || ptr < 4 || ptr%4 != 0 || (ptr as u64)+(bytes as u64) > capacity { return false; }
    let address = base+(ptr as u64);
    let _ = copy_to_guest(address,count,4);
    var at: u64 = 4;
    while at < bytes as u64 {
        let n = read_body(fd,address+at,(bytes as u64)-at);
        if n <= 0 { return false; }
        at += n as! u64;
    }
    var op: u32 = 0;
    let _ = copy_from_guest(op,address+8,4);
    if op == 0 { state.stopped = 1; }
    out = ptr as u64;
    return true;
}

export fn pen_guest_exchange(state: AotExchange&, call: u64, index: u32, cap: u64, arg: u64, out: u64&) -> i32 {
    if index != 0 || cap != state.capability || state.busy != 0 || state.stopped != 0 { return 1; }
    state.busy = 1;
    var base: u64 = 0;
    var capacity: u64 = 0;
    wtime_aot_active_mem_data(call,base,capacity);
    if base == 0 || arg < 4 || arg > 0xffffffff || arg%4 != 0 || arg+4 > capacity { return 1; }
    var count: u32 = 0;
    let _ = copy_from_guest(count,base+arg,4);
    let bytes = 4+4*(count as u64);
    if arg+bytes > capacity || count == 0 { return 1; }
    var at: u64 = 0;
    while at < bytes {
        let n = write_packet(1,base+arg+at,bytes-at);
        if n <= 0 { return 1; }
        at += n as! u64;
    }
    if !receive(call,0,out,state) { return 1; }
    state.busy = 0;
    return 0;
}
