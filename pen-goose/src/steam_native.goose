extern "libc.so.6" {
    fn steam_open(name: const u8&, mode: i32) -> u64 = "dlopen";
    fn steam_lookup(lib: u64, name: const u8&) -> u64 = "dlsym";
    fn steam_close(lib: u64) -> i32 = "dlclose";
    fn steam_length(src: u64, n: u64) -> u64 = "strnlen";
    fn steam_copy(dst: u8&, src: u64, n: u64) -> u64 = "memcpy";
}

fn steam_symbol(lib: u64, name: const u8[:]) -> bool {
    var bytes: u8[>..] = [];
    bytes.append(name);
    bytes.push(0);
    return steam_lookup(lib,bytes[0]) != 0;
}
