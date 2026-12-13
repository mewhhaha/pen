import std;
import os;
import binary;
import gpu_native;
import window_wire;

fn main() {
    var device = GpuDevice {};
    var input: u8[>..] = [];
    var output: u8[>..] = [];
    var status = 0;
    while read_exact(input,4) {
        let op = binary::u32le(input,0);
        if op == 0 { send_word(0); break; }
        if op != WINDOW_GPU || !gpu_exchange(device,input,output) { status = 1; break; }
    }
    if device.callbacks != 0 { gpu_device_close(device); }
    exit(status);
}
