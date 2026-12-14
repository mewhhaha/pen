import window;
import steam_device;
import binary;
import window_wire;
import os;
import gpu_loop;
import gpu_native;

extern "libSDL2-2.0.so.0" {
    fn upload_mapped(texture: u64, rect: u64, address: u64, pitch: i32) -> i32 = "SDL_UpdateTexture";
}

fn main() {
    if arg_count() == 2 {
        var mode: u8[>..] = [];
        arg(1,mode);
        if mode[..] == "--steam-restart" { steam_restart(); return; }
        if mode[..] == "--headless" { gpu_loop(); return; }
    }
    var device = GpuDevice {};
    var pixels: u8[>..] = [];
    window_loop() { bytes,texture,w,h,local =>
        var ok = false;
        if local {
            // The adapter query precedes the first live frame. Fail the
            // device on a bad submission so the player cannot retry a tick.
            if device.device != 0 && read_exact(bytes,4) {
                let header = binary::u32le(bytes,0);
                // SDL copies each row with its original WebGPU pitch.
                // Present only when the matching audio packet arrives.
                var uploaded = false;
                ok = gpu_receive_rows(device,bytes,header) { address,width,height,bpp,pitch =>
                    uploaded = width == w as u32 && height == h as u32 && bpp == 4 &&
                               upload_mapped(texture,0,address,pitch as i32) == 0;
                    uploaded
                };
                ok = ok && uploaded;
            }
            if !ok { write_stderr("WebGPU window submission failed\n"); }
        } else { ok = gpu_exchange(device,bytes,pixels); }
        ok
    };
    if device.callbacks != 0 { gpu_device_close(device); }
}
