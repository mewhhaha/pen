extern "libc.so.6" {
    fn trace_frames(frames: u64&, count: i32) -> i32 = "backtrace";
    fn trace_write(frames: const u64&, count: i32, fd: i32) = "backtrace_symbols_fd";
    fn trace_label(fd: i32, message: const u8&, count: u64) -> i64 = "write";
    fn report(fd: i32, message: u64, count: u64) -> i64 = "write";
}

fn gpu_trace() {
    var frames: u64[64] = [0;64];
    let count = trace_frames(frames[0],64);
    if count > 0 {
        let label = "\nGPU backtrace\n";
        let _ = trace_label(2,label[0],label.len as u64);
        trace_write(frames[0],count,2);
    }
}
