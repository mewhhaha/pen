// The POSIX worker arms a timer only while guest code is running.
// The Windows host applies the same deadline to each outstanding reply.
extern "libc.so.6" {
    fn alarm(seconds: u32) -> u32;
    fn read_name(fd: i32, dst: u8&, n: u64) -> i64 = "read";
    fn read_size(fd: i32, out: u32&, n: u64) -> i64 = "read";
    fn write_packet(fd: i32, src: u64, n: u64) -> i64 = "write";
    fn pipe_size(fd: i32, command: i32, bytes: i64) -> i32 = "fcntl";
    fn write_words(fd: i32, src: const u32&, n: u64) -> i64 = "write";
}

// Let a whole packet fit in the pipe, so neither side sleeps while the
// other copies the rest. Linux only. Other kernels refuse the command and
// keep their own size.
const SET_PIPE_SIZE: i32 = 1031;
const PACKET_PIPE: i64 = 1048576;

fn widen_pipes() {
    let _ = pipe_size(0,SET_PIPE_SIZE,PACKET_PIPE);
    let _ = pipe_size(1,SET_PIPE_SIZE,PACKET_PIPE);
}
