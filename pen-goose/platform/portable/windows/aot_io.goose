// The parent owns the execution deadline and closes an expired worker.
// Keep DOS EOF and newline conversion out of the binary packet stream.
extern "ucrtbase.dll" {
    fn read_bytes(fd:i32, dst:u8&, n:u32) -> i32 = "_read";
    fn read_count(fd:i32, dst:u32&, n:u32) -> i32 = "_read";
    fn copy_packet(dst:u8&, src:u64, n:u64) -> u64 = "memcpy";
    fn write_bytes(fd:i32, src:const u8&, n:u32) -> i32 = "_write";
    fn write_array(fd:i32, src:const u32&, n:u32) -> i32 = "_write";
}

fn alarm(seconds:u32) -> u32 { return 0; }
fn read_name(fd:i32, dst:u8&, n:u64) -> i64 { return read_bytes(fd,dst,n as! u32) as i64; }
fn read_size(fd:i32, out:u32&, n:u64) -> i64 { return read_count(fd,out,n as! u32) as i64; }
// Untouched guest pages have no storage until the guest or host faults on
// them, and a system call reports an error there instead. Copy first.
var packet: u8[65536] = [0; 65536];
fn write_packet(fd:i32, src:u64, n:u64) -> i64 {
    let count = min(n,65536);
    let _ = copy_packet(packet[0],src,count);
    return write_bytes(fd,packet[0],count as! u32) as i64;
}
fn write_words(fd:i32, src:const u32&, n:u64) -> i64 { return write_array(fd,src,n as! u32) as i64; }

// The host creates these pipes, with a size of its own choice.
fn widen_pipes() {}
