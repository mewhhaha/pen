import window;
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
    window_loop() { bytes => gpu_exchange(device,bytes,pixels) };
    if device.callbacks != 0 { gpu_device_close(device); }
}
