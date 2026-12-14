import window;
import binary;
import window_wire;
import os;
import gpu_loop;
import gpu_native;

fn main() {
    if arg_count() == 2 {
        var mode: u8[>..] = [];
        arg(1,mode);
        if mode[..] == "--headless" { gpu_loop(); return; }
    }
    var device = GpuDevice {};
    var pixels: u8[>..] = [];
    window_loop() { bytes,picture,local =>
        var ok = false;
        if local {
            // The adapter query precedes the first live frame. Fail the
            // device on a bad submission so the player cannot retry a tick.
            if device.device != 0 && read_exact(bytes,4) {
                let header = binary::u32le(bytes,0);
                ok = gpu_receive(device,bytes,picture,header);
            }
            if !ok { write_stderr("WebGPU window submission failed\n"); }
        } else { ok = gpu_exchange(device,bytes,pixels); }
        ok
    };
    if device.callbacks != 0 { gpu_device_close(device); }
}
