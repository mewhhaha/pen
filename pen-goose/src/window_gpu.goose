import window;
import gpu_native;

fn main() {
    var device = GpuDevice {};
    var pixels: u8[>..] = [];
    window_loop() { bytes => gpu_exchange(device,bytes,pixels) };
    if device.callbacks != 0 { gpu_device_close(device); }
}
