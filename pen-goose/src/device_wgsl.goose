// Optional device-independent validation in wgpu-native. Use the same
// include-expanded source as the adapter, with a bounded text reply.
import os;
import std;
import native_library;
import gpu_wire;
import window_wire;
import device_recipes;

extern "libwgpu_native.so" {
    fn wgpuExtValidateWGSL(code: const u8&, length: u64, message: u8&, capacity: u64) -> u64;
}

fn device_check_wgsl(input: u8[>..]&) -> bool {
    if !device_read_asset(input) || input.len == 0 { return false; }
    let lib = dlopen("libwgpu_native.so\0"[0],2);
    let supported = lib != 0 && dlsym(lib,"wgpuExtValidateWGSL\0"[0]) != 0;
    if lib != 0 { let _ = dlclose(lib); }
    if !supported { send_word(G_NO_WGSL_VALIDATOR); return true; }
    var message: u8[>..] = [];
    message.resize(G_WGSL_DIAGNOSTIC,0);
    let n = wgpuExtValidateWGSL(input[0],input.len as u64,message[0],message.len as u64);
    if n > message.len as u64 { return false; }
    send_word(n as u32);
    if n > 0 {
        write_stdout(message[..n as i64]);
        flush_stdout();
    }
    return true;
}
