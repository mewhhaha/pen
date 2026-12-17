// Exercise the real GPU command stream on a machine without an HDR
// monitor. Only the monitor capabilities come from the test.
import std;
import os;
import gpu_loop;
import gpu_wire;
import gpu_native;
import webgpu_abi;

fn main() {
    var name: u8[>..] = [];
    let _ = env("TEST_DISPLAY",name);
    var caps = DisplayCapabilities { float_spaces: 34, ten_bit_spaces: 8 };
    if name[..] == "sdr" { caps.headroom = 1.0; }
    if name[..] == "linear" {
        caps.float_spaces = 2;
        caps.white = 160.0;
        caps.headroom = 4.0;
    }
    if name[..] == "pq" {
        caps.float_spaces = 0;
        caps.white = 200.0;
    }
    let display = gpu_display(caps);
    var d = GpuDevice {screen: display};
    if arg_count() == 2 {
        d.surface_format = if display.space == G_HDR10 { WGPUTextureFormat_RGB10A2Unorm }
                           else if display.space != 0 { WGPUTextureFormat_RGBA16Float }
                           else { WGPUTextureFormat_BGRA8Unorm };
        if !gpu_device_open(d,false) || !gpu_surface_pipeline(d) { exit(1); }
        print(display.space," ",display.white," ",display.headroom);
        gpu_device_close(d);
        return;
    }
    gpu_serve(d);
}
