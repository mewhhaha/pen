import device_entry;
import window;
import steam_device;
import opus_device;
import os;

fn main() {
    prepare_device();
    if arg_count() == 2 {
        var mode: u8[>..] = [];
        arg(1,mode);
        if mode[..] == "--steam-restart" { steam_restart(); return; }
        if mode[..] == "--audio" { audio_loop(); return; }
    }
    window_loop() { bytes,texture,w,h,local => false };
}
