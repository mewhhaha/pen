// POSIX handles shared by the device callbacks and Steamworks.
extern "libc.so.6" {
    fn dlopen(name: const u8&, mode: i32) -> u64;
    fn dlsym(lib: u64, name: const u8&) -> u64;
    fn dlclose(lib: u64) -> i32;
    fn workshop_dir(pattern: u8&) -> u64 = "mkdtemp";
}

fn workshop_temp(directory: u8[:]) -> i64 {
    let pattern = "/var/tmp/pen-workshop-XXXXXX";
    for i in pattern.len { directory[i] = pattern[i]; }
    directory[pattern.len] = 0;
    if workshop_dir(directory[0]) == 0 { return 0; }
    return pattern.len;
}

// Steamworks packs Workshop result fields to four bytes.
const WORKSHOP_ITEM_OFFSET:i64 = 4;
const WORKSHOP_CREATE_SIZE:i32 = 16;
const WORKSHOP_SUBSCRIPTION_SIZE:i32 = 12;
