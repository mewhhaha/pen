import std;
import os;

extern "kernel32.dll" {
    fn trace_stack(skip: u32, count: u32, frames: u64&, hash: u64) -> u16 = "RtlCaptureStackBackTrace";
}
extern "ucrtbase.dll" {
    fn write_message(fd: i32, message: u64, count: u32) -> i32 = "_write";
}

fn report(fd: i32, message: u64, count: u64) -> i64 {
    return write_message(fd,message,count as! u32) as i64;
}

fn gpu_trace() {
    var frames: u64[64] = [0;64];
    let count = trace_stack(0,64,frames[0],0);
    write_stderr("\nGPU backtrace\n");
    for i in count as i64 { write_stderr(str(frames[i],"\n")); }
}
