// Optional native Vulkan pipeline cache. The key and bytes match
// wgpu::util::pipeline_cache_key and wgpu's own cache format. The file
// is always from the user's cache directory, never from a game package.
import native_library;
import os;
import std;
import webgpu_abi;

extern "libc.so.6" {
    fn copy_cache_bytes(out: u8&, address: u64, count: u64) -> u64 = "memcpy";
}
extern "libwgpu_native.so" {
    fn wgpuExtDeviceCreatePipelineCache(device: u64, data: u64, length: u64) -> u64;
    fn wgpuExtPipelineCacheGetData(cache: u64, data: u64&) -> u64;
    fn wgpuExtPipelineCacheRelease(cache: u64);
}

// Custom WGPUChainedStruct for both pipeline descriptors.
struct PipelineCacheEntry {
    chain: WGPUChainedStruct = WGPUChainedStruct { sType: 0x6e010003 },
    cache: u64 = 0,
}

const PIPELINE_CACHE_LIMIT: i64 = 256*1024*1024;
struct NativeCache {
    entry: PipelineCacheEntry = PipelineCacheEntry {},
    dirty: bool = false,
    path: u8[>..] = [],
}

fn gpu_cache_supported() -> bool {
    let lib = dlopen("libwgpu_native.so\0"[0],2);
    if lib == 0 { return false; }
    let available = dlsym(lib,"wgpuExtDeviceCreatePipelineCache\0"[0]) != 0 &&
                    dlsym(lib,"wgpuExtPipelineCacheGetData\0"[0]) != 0 &&
                    dlsym(lib,"wgpuExtPipelineCacheRelease\0"[0]) != 0;
    let _ = dlclose(lib);
    return available;
}

fn gpu_cache_path(c: NativeCache&, adapter: const WGPUAdapterInfo&) -> bool {
    if adapter.backendType != WGPUBackendType_Vulkan { return false; }
    var dir: u8[>..] = [];
    if !env("XDG_CACHE_HOME",dir) || dir.len == 0 || dir[0] != '/' {
        dir.clear();
        if !env("HOME",dir) || dir.len == 0 || dir[0] != '/' { return false; }
        dir.append("/.cache");
    }
    if !make_dir(dir) { return false; }
    dir.append("/pen");
    if !make_dir(dir) { return false; }
    dir.append("/pipelines");
    if !make_dir(dir) { return false; }
    c.path.append(str(dir,"/wgpu_pipeline_cache_vulkan_",adapter.vendorID,"_",adapter.deviceID));
    return true;
}

fn gpu_cache_open(c: NativeCache&, device: u64) {
    var bytes: u8[>..] = [];
    // The library checks adapter, driver, ABI and length. Stale or
    // incomplete bytes start an empty cache on the same device.
    let _ = read_file(c.path,0,PIPELINE_CACHE_LIMIT+1,bytes);
    if bytes.len > PIPELINE_CACHE_LIMIT { bytes.clear(); }
    let address: u64 = if bytes.len == 0 { 0 } else { gpu_address(bytes[0]) };
    c.entry.cache = wgpuExtDeviceCreatePipelineCache(device,address,bytes.len as u64);
}

// Keep file IO off the frame path. Concurrent players can only observe
// a complete file, even if a process exits while writing the next one.
fn gpu_cache_close(c: const NativeCache&) {
    if c.entry.cache == 0 { return; }
    if c.dirty {
        var address: u64 = 0;
        let size = wgpuExtPipelineCacheGetData(c.entry.cache,address);
        if address != 0 && size != 0 && size <= PIPELINE_CACHE_LIMIT as u64 {
            var bytes: u8[>..] = [];
            bytes.resize(size as i64,0);
            let _ = copy_cache_bytes(bytes[0],address,size);
            if !write_file_atomic(c.path,bytes) {
                write_stderr(str("warning: could not save pipeline cache ",c.path,"\n"));
            }
        }
    }
    wgpuExtPipelineCacheRelease(c.entry.cache);
}
