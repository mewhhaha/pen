// Use one origin for module loading, device setup and the first picture.
import std;
import os;
import binary;
import gpu_wire;
import window_wire;

fn startup_begin() -> i64 {
    var enabled: u8[>..] = [];
    if env("PEN_STARTUP",enabled) && enabled[..] != "0" { return clock_ns(); }
    return 0;
}

fn startup_mark(origin: i64, phase: const u8[:]) {
    write_stderr(str("startup: ",phase," at ",(clock_ns()-origin+500000)/1000000," ms\n"));
}

// The device opens on its first command. Read progress in order so the
// host and device processes never need to agree on a clock origin.
fn startup_device(origin: i64) -> bool {
    send_word(WINDOW_GPU);
    send_word(G_QUERY_STARTUP);
    var reply: u8[>..] = [];
    while read_exact(reply,4) {
        let phase = binary::u32le(reply,0);
        if phase == 1 { startup_mark(origin,"GPU adapter found"); }
        else if phase == 2 { startup_mark(origin,"GPU device open"); }
        else if phase == 3 { startup_mark(origin,"GPU ready"); return true; }
        else { return false; }
    }
    return false;
}
