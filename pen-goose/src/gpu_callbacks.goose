// Device callback ABI. A separate Goose library lets wgpu-native deliver
// responses without re-entering the Goose caller. The device requests only
// synchronous operations or completions dispatched by its own poll thread.
// Each result is copied to storage the device keeps until completion.
struct GpuMessage {
    data: u64,
    length: u64,
}

extern "libc.so.6" {
    fn copy_value(dest: u64, src: const u64&, count: u64) -> u64 = "memcpy";
    fn report(fd: i32, message: u64, count: u64) -> i64 = "write";
}

// Goose passes a fixed record reference as one machine address. The
// generated overloads expose it as an opaque token for nested descriptors.
export fn pen_gpu_address(p: u64) -> u64 { return p; }

fn gpu_report(message: GpuMessage) {
    if message.data != 0 && message.length > 0 && message.length < 1048576 {
        let _ = report(2,message.data,message.length);
    }
}

export fn pen_gpu_request(status: u32, handle: u64, message: GpuMessage, dst: u64, unused: u64) {
    if status != 1 { gpu_report(message); }
    let result: u64[2] = [status as u64,handle];
    let _ = copy_value(dst,result[0],16);
}

export fn pen_gpu_map(status: u32, message: GpuMessage, dst: u64, unused: u64) {
    if status != 1 { gpu_report(message); }
    let result = status as u64;
    let _ = copy_value(dst,result,8);
}

export fn pen_gpu_error(device: u64, kind: u32, message: GpuMessage, dst: u64, unused: u64) {
    gpu_report(message);
    let result = kind as u64;
    let _ = copy_value(dst,result,8);
}
