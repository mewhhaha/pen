import std;
import os;
import binary;
import gpu_native;
import opus_device;
import window_wire;

// Serve offscreen GPU and Opus requests without initializing SDL.
fn gpu_loop() {
    var device = GpuDevice {};
    gpu_serve(device);
}

fn gpu_serve(device: GpuDevice&) {
    var opus = OpusDevice {};
    var input: u8[>..] = [];
    var output: u8[>..] = [];
    var status = 0;
    while read_exact(input,4) {
        let op = binary::u32le(input,0);
        if op == 0 { send_word(0); break; }
        let ok = if op == WINDOW_GPU { gpu_exchange(device,input,output) }
                 else { opus_request(opus,op,input) };
        if !ok { status = 1; break; }
    }
    close_tracks(opus);
    if device.callbacks != 0 { gpu_device_close(device); }
    exit(status);
}
