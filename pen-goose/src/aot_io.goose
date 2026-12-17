// The POSIX worker arms a timer only while guest code is running.
// The Windows host applies the same deadline to each outstanding reply.
extern "libc.so.6" {
    fn alarm(seconds: u32) -> u32;
    fn read_name(fd: i32, dst: u8&, n: u64) -> i64 = "read";
    fn read_size(fd: i32, out: u32&, n: u64) -> i64 = "read";
    fn write_packet(fd: i32, src: u64, n: u64) -> i64 = "write";
    fn write_words(fd: i32, src: const u32&, n: u64) -> i64 = "write";
}
