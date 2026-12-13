// Offline libopusfile transport. No SDL, audio output or filesystem access.
import os;
import binary;
import window_wire;
import opus_device;

fn main() {
    var d = OpusDevice {};
    var bytes: u8[>..] = [];
    while read_exact(bytes,4) {
        let kind = binary::u32le(bytes,0);
        if kind == WINDOW_CLOSE {
            close_tracks(d);
            send_word(0);
            return;
        }
        if !opus_request(d,kind,bytes) { break; }
    }
    close_tracks(d);
    exit(1);
}
