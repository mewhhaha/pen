import window;
import opus_device;
import os;

fn main() {
    if arg_count() == 2 {
        var mode: u8[>..] = [];
        arg(1,mode);
        if mode[..] == "--audio" { audio_loop(); return; }
    }
    window_loop() { bytes,texture,w,h,local => false };
}
