import native_library;
import gpu_cache;
import device_recipes;
import asset_worker;
import device_wgsl;
import texture;
// A small native WebGPU command consumer. Only Goose's native FFI
// touches handles. It receives data and WGSL, never game file paths.
import std;
import os;
import binary;
import webgpu_abi;
import gpu_wire;
import texture_formats;
import gpu_reader;
import window_wire;

extern "libc.so.6" {
    fn copy_pixels(out: u8&, address: u64, count: u64) -> u64 = "memcpy";
}
extern "libpen-gpu-callbacks.so" {
    fn gpu_init_callbacks(argc: i32, argv: u64) = "goose_init";
    fn gpu_exit_callbacks() = "goose_exit";
}
extern "libwgpu_native.so" {
    fn wgpuExtSurfaceDisplayCapabilities(surface: u64, adapter: u64, caps: DisplayCapabilities&) -> bool;
    fn wgpuExtSurfaceConfigureColorSpace(surface: u64, config: const WGPUSurfaceConfiguration&, space: u32);
    // Optional wgpu-native extension. Goose resolves symbols on first
    // use, after wgpuAdapterHasFeature confirms support.
    fn wgpuExtDeviceCreateTriangleBlas(device: u64, vertices: u32, flags: u8, geometry: u8) -> u64;
    fn wgpuExtDeviceCreateTlas(device: u64, capacity: u32, flags: u8) -> u64;
    fn wgpuExtBlasRelease(blas: u64);
    fn wgpuExtTlasRelease(tlas: u64);
    fn wgpuExtCommandEncoderBuildTriangleBlas(encoder: u64, blas: u64, buffer: u64, first: u32, stride: u64) -> bool;
    fn wgpuExtCommandEncoderBuildTlas(encoder: u64, tlas: u64, data: const NativePlacement&, count: u32) -> bool;
}

// Resolve the standard WebGPU API at load time.
extern fn wgpuCreateInstance(desc: u64) -> u64;
extern fn wgpuInstanceRequestAdapter(ins: u64, opts: const WGPURequestAdapterOptions&, cb: WGPURequestAdapterCallbackInfo) -> WGPUFuture;
extern fn wgpuAdapterHasFeature(adapter: u64, feature: u32) -> u32;
extern fn wgpuAdapterGetInfo(adapter: u64, info: WGPUAdapterInfo&) -> u32;
extern fn wgpuAdapterInfoFreeMembers(info: WGPUAdapterInfo);
extern fn wgpuAdapterGetLimits(adapter: u64, limits: WGPULimits&) -> u32;
extern fn wgpuAdapterRequestDevice(adapter: u64, desc: const WGPUDeviceDescriptor&, cb: WGPURequestDeviceCallbackInfo) -> WGPUFuture;
extern fn wgpuDeviceGetQueue(device: u64) -> u64;
extern fn wgpuQueueGetTimestampPeriod(queue: u64) -> f32;
extern fn wgpuDeviceCreateQuerySet(device: u64, desc: const WGPUQuerySetDescriptor&) -> u64;
extern fn wgpuQuerySetRelease(queries: u64);
extern fn wgpuCommandEncoderWriteTimestamp(enc: u64, queries: u64, index: u32);
extern fn wgpuCommandEncoderResolveQuerySet(enc: u64, queries: u64, first: u32, count: u32, dest: u64, offset: u64);
extern fn wgpuCommandEncoderCopyBufferToBuffer(enc: u64, src: u64, start: u64, dst: u64, offset: u64, size: u64);
extern fn wgpuQueueRelease(queue: u64);
extern fn wgpuDeviceRelease(device: u64);
extern fn wgpuAdapterRelease(adapter: u64);
extern fn wgpuInstanceRelease(ins: u64);
extern fn wgpuDeviceCreateBuffer(device: u64, desc: const WGPUBufferDescriptor&) -> u64;
extern fn wgpuDeviceCreateTexture(device: u64, desc: const WGPUTextureDescriptor&) -> u64;
extern fn wgpuTextureCreateView(texture: u64, desc: const WGPUTextureViewDescriptor&) -> u64;
extern fn wgpuDeviceCreateSampler(device: u64, desc: const WGPUSamplerDescriptor&) -> u64;
extern fn wgpuDeviceCreateShaderModule(device: u64, desc: const WGPUShaderModuleDescriptor&) -> u64;
extern fn wgpuDeviceCreateBindGroupLayout(device: u64, desc: const WGPUBindGroupLayoutDescriptor&) -> u64;
extern fn wgpuDeviceCreateBindGroup(device: u64, desc: const WGPUBindGroupDescriptor&) -> u64;
extern fn wgpuDeviceCreatePipelineLayout(device: u64, desc: const WGPUPipelineLayoutDescriptor&) -> u64;
extern fn wgpuDeviceCreateComputePipeline(device: u64, desc: const WGPUComputePipelineDescriptor&) -> u64;
extern fn wgpuComputePipelineRelease(pipeline: u64);
extern fn wgpuCommandEncoderBeginComputePass(enc: u64, desc: u64) -> u64;
extern fn wgpuComputePassEncoderSetPipeline(pass: u64, pipeline: u64);
extern fn wgpuComputePassEncoderSetBindGroup(pass: u64, idx: u32, group: u64, n: u64, offsets: u64);
extern fn wgpuComputePassEncoderDispatchWorkgroups(pass: u64, x: u32, y: u32, z: u32);
extern fn wgpuComputePassEncoderEnd(pass: u64);
extern fn wgpuComputePassEncoderRelease(pass: u64);
extern fn wgpuDeviceCreateRenderPipeline(device: u64, desc: const WGPURenderPipelineDescriptor&) -> u64;
extern fn wgpuDeviceCreateCommandEncoder(device: u64, desc: u64) -> u64;
extern fn wgpuQueueWriteBuffer(queue: u64, buffer: u64, offset: u64, data: const u8&, size: u64);
extern fn wgpuQueueWriteTexture(queue: u64, dest: const WGPUTexelCopyTextureInfo&, data: const u8&, size: u64,
                            layout: const WGPUTexelCopyBufferLayout&, extent: const WGPUExtent3D&);
extern fn wgpuCommandEncoderBeginRenderPass(enc: u64, desc: const WGPURenderPassDescriptor&) -> u64;
extern fn wgpuCommandEncoderCopyTextureToBuffer(enc: u64, src: const WGPUTexelCopyTextureInfo&, dest: const WGPUTexelCopyBufferInfo&, size: const WGPUExtent3D&);
extern fn wgpuCommandEncoderCopyTextureToTexture(enc: u64, src: const WGPUTexelCopyTextureInfo&, dest: const WGPUTexelCopyTextureInfo&, size: const WGPUExtent3D&);
extern fn wgpuRenderPassEncoderSetBlendConstant(pass: u64, color: const WGPUColor&);
extern fn wgpuRenderPassEncoderSetStencilReference(pass: u64, reference: u32);
extern fn wgpuRenderPassEncoderSetPipeline(pass: u64, pipeline: u64);
extern fn wgpuRenderPassEncoderSetBindGroup(pass: u64, idx: u32, group: u64, n: u64, offsets: u64);
extern fn wgpuRenderPassEncoderSetVertexBuffer(pass: u64, idx: u32, buffer: u64, offset: u64, size: u64);
extern fn wgpuRenderPassEncoderSetIndexBuffer(pass: u64, buffer: u64, fmt: u32, offset: u64, size: u64);
extern fn wgpuRenderPassEncoderSetViewport(pass: u64, x: f32, y: f32, width: f32, height: f32, low: f32, high: f32);
extern fn wgpuRenderPassEncoderSetScissorRect(pass: u64, x: u32, y: u32, width: u32, height: u32);
extern fn wgpuRenderPassEncoderDraw(pass: u64, vertices: u32, instances: u32, first: u32, firstInstance: u32);
extern fn wgpuCommandEncoderClearBuffer(enc: u64, buffer: u64, offset: u64, size: u64);
extern fn wgpuRenderPassEncoderMultiDrawIndexedIndirect(pass: u64, buffer: u64, offset: u64, count: u32);
extern fn wgpuRenderPassEncoderMultiDrawIndexedIndirectCount(pass: u64, buffer: u64, offset: u64, counts: u64, at: u64, limit: u32);
extern fn wgpuRenderPassEncoderDrawIndexedIndirect(pass: u64, buffer: u64, offset: u64);
extern fn wgpuRenderPassEncoderDrawIndexed(pass: u64, indices: u32, instances: u32, first: u32, baseVertex: i32, firstInstance: u32);
extern fn wgpuRenderPassEncoderEnd(pass: u64);
extern fn wgpuCommandEncoderFinish(enc: u64, desc: u64) -> u64;
extern fn wgpuQueueSubmit(queue: u64, count: u64, commands: const u64&);
extern fn wgpuBufferMapAsync(buffer: u64, mode: u64, offset: u64, size: u64, cb: WGPUBufferMapCallbackInfo) -> WGPUFuture;
extern fn wgpuDevicePoll(device: u64, wait: u32, index: u64) -> u32;
extern fn wgpuBufferGetConstMappedRange(buffer: u64, offset: u64, size: u64) -> u64;
extern fn wgpuBufferUnmap(buffer: u64);
extern fn wgpuBufferRelease(buffer: u64);
extern fn wgpuTextureViewRelease(view: u64);
extern fn wgpuTextureRelease(texture: u64);
extern fn wgpuSamplerRelease(sampler: u64);
extern fn wgpuShaderModuleAddRef(shader: u64);
extern fn wgpuShaderModuleRelease(shader: u64);
extern fn wgpuBindGroupLayoutRelease(layout: u64);
extern fn wgpuBindGroupRelease(group: u64);
extern fn wgpuPipelineLayoutRelease(layout: u64);
extern fn wgpuRenderPipelineRelease(pipeline: u64);
extern fn wgpuRenderPassEncoderRelease(pass: u64);
extern fn wgpuCommandEncoderRelease(enc: u64);
extern fn wgpuCommandBufferRelease(command: u64);
extern fn wgpuDeviceCreateRenderBundleEncoder(device: u64, desc: const WGPURenderBundleEncoderDescriptor&) -> u64;
extern fn wgpuRenderBundleEncoderSetPipeline(encoder: u64, pipeline: u64);
extern fn wgpuRenderBundleEncoderSetBindGroup(encoder: u64, slot: u32, group: u64, count: u64, offsets: u64);
extern fn wgpuRenderBundleEncoderSetVertexBuffer(encoder: u64, slot: u32, buffer: u64, offset: u64, size: u64);
extern fn wgpuRenderBundleEncoderSetIndexBuffer(encoder: u64, buffer: u64, format: u32, offset: u64, size: u64);
extern fn wgpuRenderBundleEncoderDrawIndexed(encoder: u64, count: u32, instances: u32, first: u32, base: i32, start: u32);
extern fn wgpuRenderBundleEncoderDrawIndexedIndirect(encoder: u64, buffer: u64, offset: u64);
extern fn wgpuRenderBundleEncoderFinish(encoder: u64, desc: u64) -> u64;
extern fn wgpuRenderBundleEncoderRelease(encoder: u64);
extern fn wgpuRenderBundleRelease(bundle: u64);
extern fn wgpuRenderPassEncoderExecuteBundles(pass: u64, count: u64, bundles: const u64&);
extern fn wgpuInstanceCreateSurface(ins: u64, desc: const WGPUSurfaceDescriptor&) -> u64;
extern fn wgpuSurfaceGetCapabilities(surface: u64, adapter: u64, caps: WGPUSurfaceCapabilities&) -> u32;
extern fn wgpuSurfaceCapabilitiesFreeMembers(caps: WGPUSurfaceCapabilities);
extern fn wgpuSurfaceConfigure(surface: u64, config: const WGPUSurfaceConfiguration&);
extern fn wgpuSurfaceGetCurrentTexture(surface: u64, tex: WGPUSurfaceTexture&);
extern fn wgpuSurfacePresent(surface: u64) -> u32;
extern fn wgpuSurfaceUnconfigure(surface: u64);
extern fn wgpuSurfaceRelease(surface: u64);

// Private extension numbers and record layouts match wgpu-ray-query.patch.
const NATIVE_RAY_QUERY: u32 = 0x6e010001;
const NATIVE_TLAS_ENTRY: u32 = 0x6e010002;
const FAST_TRACE: u8 = 4;
const OPAQUE_GEOMETRY: u8 = 1;

struct NativeTlasEntry {
    chain: WGPUChainedStruct = WGPUChainedStruct {sType: NATIVE_TLAS_ENTRY},
    tlas: u64 = 0,
}

struct NativePlacement {
    blas: u64 = 0,
    transform: f32[12] = [0.0;12],
    index: u32 = 0,
    mask: u32 = 255,
}

struct DepthBundle {
    bundle: u64 = 0,
    start: i64 = 0,
    capacity: i64 = 0,
    length: i64 = 0,
    draws: i64 = 0,
}

struct DeviceResource {
    shadow_views: u64 = 0,
    capacity: u32 = 0,
    kind: u32 = 0,
    handle: u64 = 0,
    view: u64 = 0,
}

// A frame can include five compute stages per probe grid and two grids,
// plus culling, shadow, scene, volume, diffusion and composition passes.
const G_MARKS: i64 = 64;

// Own the callback word and section order until device polling has
// delivered the map. A busy GPU can skip a sample without blocking play.
struct GpuSample {
    buffer: u64 = 0, status: u64 = 0,
    serial: u64 = 0, marks: i64 = 0,
    sections: u32[G_MARKS] = [0;G_MARKS],
}

root struct GpuDevice {
    compiler_threads: i64[3] = [0;3],
    compiler_count: i64 = 0,
    compiler_limit: i64 = 0,
    compiler_failed: bool = false,
    pending: i64 = 0,
    queued: bool = false,
    queue_ok: bool = false,
    loader: AssetLoader = AssetLoader {},
    opening: OpeningBatch = OpeningBatch {},
    cache: NativeCache = NativeCache {},
    callbacks: u64 = 0,
    on_map: u64 = 0,
    period: f32 = 0.0,
    queries: u64 = 0,
    resolved: u64 = 0,
    marks: i64 = 0,
    sections: u32[G_MARKS] = [0;G_MARKS],
    fresh: bool = false,
    times: f32[G_TIME_COUNT] = [-1.0;G_TIME_COUNT],
    samples: GpuSample[4] = [GpuSample {};4],
    serial: u64 = 0, latest: u64 = 0,
    encoding: i64 = 0,
    submission: f32[5] = [0.0;5],
    // One bit per (shadow view, joint buffer) pair.
    shadows: DepthBundle[64] = [DepthBundle {};64],
    shadow_keys: u8[>..] = [],
    instance: u64 = 0,
    adapter: u64 = 0,
    features: u32 = 0,
    storage_budget: u32 = G_STORAGE_BUDGET,
    device: u64 = 0,
    queue: u64 = 0,
    error: u64 = 0,
    encoder: u64 = 0,
    pass: u64 = 0,
    readback: u64 = 0,
    capacity: u64 = 0,
    objects: DeviceResource[>..] = [],
    // Optional direct window swapchain presentation.
    window_sub: u32 = 0,
    metal_view: u64 = 0,
    window_display: u64 = 0,
    window_handle: u64 = 0,
    surface: u64 = 0,
    surface_format: u32 = 0,
    screen: GpuDisplay = GpuDisplay {},
    surface_alpha: u32 = 0,
    surface_present: u32 = 0,
    surface_w: u32 = 0,
    surface_h: u32 = 0,
    surface_configured: bool = false,
    blit_layout: u64 = 0,
    blit_pipeline: u64 = 0,
    blit_sampler: u64 = 0,
    upload_tex: u64 = 0,
    upload_view: u64 = 0,
    upload_w: u32 = 0,
    upload_h: u32 = 0,
    direct_present: bool = false,
    present_id: u32 = 0,
    present_w: u32 = 0,
    present_h: u32 = 0,
    blas_builds: i64 = 0,
    tlas_builds: i64 = 0,
    readback_count: i64 = 0,
    queued_count: i64 = 0,
    presented_count: i64 = 0,
}

fn gpu_attach_window(d: GpuDevice&, sub: u32, display: u64, handle: u64, w: u32, h: u32) {
    var setting: u8[>..] = [];
    if env("PEN_GPU_SURFACE",setting) && setting[..] == "0" { return; }
    if (sub == 1 || sub == 2 || sub == 4 || sub == 6) && display != 0 && handle != 0 && w > 0 && h > 0 {
        d.window_sub = sub;
        d.window_display = display;
        d.window_handle = handle;
        d.surface_w = w;
        d.surface_h = h;
    }
}

fn gpu_create_surface(d: const GpuDevice&) -> u64 {
    if d.instance == 0 || d.window_display == 0 || d.window_handle == 0 { return 0; }
    if d.window_sub == 1 {
        let src = WGPUSurfaceSourceWindowsHWND {
            chain: WGPUChainedStruct { sType: WGPUSType_SurfaceSourceWindowsHWND },
            hinstance: d.window_display, hwnd: d.window_handle,
        };
        let desc = WGPUSurfaceDescriptor { nextInChain: gpu_address(src) };
        return wgpuInstanceCreateSurface(d.instance,desc);
    }
    if d.window_sub == 4 {
        let src = WGPUSurfaceSourceMetalLayer {
            chain: WGPUChainedStruct { sType: WGPUSType_SurfaceSourceMetalLayer },
            layer: d.window_handle,
        };
        let desc = WGPUSurfaceDescriptor { nextInChain: gpu_address(src) };
        return wgpuInstanceCreateSurface(d.instance,desc);
    }
    if d.window_sub == 2 {
        let src = WGPUSurfaceSourceXlibWindow {
            chain: WGPUChainedStruct { sType: WGPUSType_SurfaceSourceXlibWindow },
            display: d.window_display,
            window: d.window_handle,
        };
        let desc = WGPUSurfaceDescriptor { nextInChain: gpu_address(src) };
        return wgpuInstanceCreateSurface(d.instance,desc);
    }
    if d.window_sub == 6 {
        let src = WGPUSurfaceSourceWaylandSurface {
            chain: WGPUChainedStruct { sType: WGPUSType_SurfaceSourceWaylandSurface },
            display: d.window_display,
            surface: d.window_handle,
        };
        let desc = WGPUSurfaceDescriptor { nextInChain: gpu_address(src) };
        return wgpuInstanceCreateSurface(d.instance,desc);
    }
    return 0;
}

fn gpu_list_contains(list: const u32[:], value: u32) -> bool {
    for item in list { if item == value { return true; } }
    return false;
}

fn gpu_pick_present_mode(modes: const u32[:]) -> u32 {
    var setting: u8[>..] = [];
    let has = env("PEN_PRESENT_MODE",setting);
    if !has || setting[..] == "auto-vsync" {
        if gpu_list_contains(modes,WGPUPresentMode_FifoRelaxed) { return WGPUPresentMode_FifoRelaxed; }
        return WGPUPresentMode_Fifo;
    }
    if setting[..] == "auto-no-vsync" {
        if gpu_list_contains(modes,WGPUPresentMode_Immediate) { return WGPUPresentMode_Immediate; }
        if gpu_list_contains(modes,WGPUPresentMode_Mailbox) { return WGPUPresentMode_Mailbox; }
        return WGPUPresentMode_Fifo;
    }
    if setting[..] == "fifo" { return WGPUPresentMode_Fifo; }
    if setting[..] == "fifo-relaxed" {
        return if gpu_list_contains(modes,WGPUPresentMode_FifoRelaxed) { WGPUPresentMode_FifoRelaxed } else { WGPUPresentMode_Fifo };
    }
    if setting[..] == "immediate" {
        return if gpu_list_contains(modes,WGPUPresentMode_Immediate) { WGPUPresentMode_Immediate } else { WGPUPresentMode_Fifo };
    }
    if setting[..] == "mailbox" {
        if gpu_list_contains(modes,WGPUPresentMode_Mailbox) { return WGPUPresentMode_Mailbox; }
        if gpu_list_contains(modes,WGPUPresentMode_Immediate) { return WGPUPresentMode_Immediate; }
        return WGPUPresentMode_Fifo;
    }
    return WGPUPresentMode_Fifo;
}

fn gpu_read_u32_array(address: u64, count: u64, out: u32[>..]&) {
    out.clear();
    if address == 0 || count == 0 { return; }
    let n = min(count as i64,64);
    var raw: u8[>..] = [];
    raw.resize(n*4,0);
    let _ = copy_pixels(raw[0],address,(n*4) as u64);
    for i in n { out.push(binary::u32le(raw,i*4)); }
}

struct DisplayCapabilities {
    float_spaces: u32 = 0,
    ten_bit_spaces: u32 = 0,
    headroom: f32 = 0.0,
    white: f32 = 0.0,
}

// Keep the same preference order and fallback luminance as pen-render.
// The display reports the color spaces separately for each pixel format.
fn gpu_display(caps: DisplayCapabilities) -> GpuDisplay {
    var screen = GpuDisplay {};
    if caps.headroom > 0.0 && caps.headroom <= 1.0 { return screen; }
    if (caps.float_spaces & 32) != 0 { screen.space = G_EXTENDED_SRGB; }
    else if (caps.float_spaces & 2) != 0 { screen.space = G_SCRGB; }
    else if (caps.ten_bit_spaces & 8) != 0 { screen.space = G_HDR10; }
    else { return screen; }
    if caps.white > 0.0 && binary::bits_of_f32(caps.white) < 0x7f800000 { screen.white = caps.white; }
    screen.headroom = if caps.headroom > 1.0 && binary::bits_of_f32(caps.headroom) < 0x7f800000 {
        caps.headroom
    } else { 1000.0/203.0 };
    return screen;
}

fn gpu_native_display(d: const GpuDevice&) -> GpuDisplay {
    var value: u8[>..] = [];
    if !env("PEN_HDR",value) || value[..] != "1" { return GpuDisplay {}; }
    let lib = dlopen("libwgpu_native.so\0"[0],2);
    if lib == 0 { return GpuDisplay {}; }
    let available = dlsym(lib,"wgpuExtSurfaceDisplayCapabilities\0"[0]) != 0 &&
                    dlsym(lib,"wgpuExtSurfaceConfigureColorSpace\0"[0]) != 0;
    let _ = dlclose(lib);
    var caps = DisplayCapabilities {};
    if available && wgpuExtSurfaceDisplayCapabilities(d.surface,d.adapter,caps) { return gpu_display(caps); }
    return GpuDisplay {};
}

fn gpu_surface_choose_caps(d: GpuDevice&) -> bool {
    var caps = WGPUSurfaceCapabilities {};
    if wgpuSurfaceGetCapabilities(d.surface,d.adapter,caps) != WGPUStatus_Success { return false; }
    var formats: u32[>..] = [];
    var modes: u32[>..] = [];
    var alphas: u32[>..] = [];
    gpu_read_u32_array(caps.formats,caps.formatCount,formats);
    gpu_read_u32_array(caps.presentModes,caps.presentModeCount,modes);
    gpu_read_u32_array(caps.alphaModes,caps.alphaModeCount,alphas);
    let usages = caps.usages;
    wgpuSurfaceCapabilitiesFreeMembers(caps);
    if (usages & (WGPUTextureUsage_RenderAttachment as u64)) == 0 || formats.len == 0 { return false; }
    var chosen: u32 = 0;
    let preferred: u32[4] = [
        WGPUTextureFormat_BGRA8Unorm,
        WGPUTextureFormat_RGBA8Unorm,
        WGPUTextureFormat_BGRA8UnormSrgb,
        WGPUTextureFormat_RGBA8UnormSrgb,
    ];
    for fmt in preferred {
        if gpu_list_contains(formats,fmt) { chosen = fmt; break; }
    }
    d.screen = gpu_native_display(d);
    if d.screen.space == G_HDR10 { chosen = WGPUTextureFormat_RGB10A2Unorm; }
    else if d.screen.space != 0 { chosen = WGPUTextureFormat_RGBA16Float; }
    if chosen == 0 { return false; }
    d.surface_format = chosen;
    d.surface_alpha = if gpu_list_contains(alphas,WGPUCompositeAlphaMode_Opaque) {
        WGPUCompositeAlphaMode_Opaque
    } else if alphas.len > 0 {
        alphas[0]
    } else {
        WGPUCompositeAlphaMode_Auto
    };
    d.surface_present = gpu_pick_present_mode(modes);
    return true;
}

fn gpu_surface_configure(d: GpuDevice&, width: u32, height: u32) {
    if d.surface == 0 || d.device == 0 || width == 0 || height == 0 { return; }
    let cfg = WGPUSurfaceConfiguration {
        device: d.device,
        format: d.surface_format,
        usage: WGPUTextureUsage_RenderAttachment as u64,
        width: width,
        height: height,
        alphaMode: d.surface_alpha,
        presentMode: d.surface_present,
    };
    if d.screen.space == 0 { wgpuSurfaceConfigure(d.surface,cfg); }
    else { wgpuExtSurfaceConfigureColorSpace(d.surface,cfg,d.screen.space); }
    d.surface_w = width;
    d.surface_h = height;
    d.surface_configured = true;
}

fn gpu_surface_pipeline(d: GpuDevice&) -> bool {
    var wgsl = str(
        "struct Out { @builtin(position) pos: vec4<f32>, @location(0) uv: vec2<f32> };\n",
        "@vertex fn vs(@builtin(vertex_index) i: u32) -> Out {\n",
        "  let x = f32((i & 1u) << 2u) - 1.0;\n",
        "  let y = 1.0 - f32((i & 2u) << 1u);\n",
        "  return Out(vec4<f32>(x, y, 0.0, 1.0), vec2<f32>(f32((i & 1u) << 1u), f32(i & 2u)));\n",
        "}\n",
        "@group(0) @binding(0) var src_tex: texture_2d<f32>;\n",
        "@group(0) @binding(1) var src_smp: sampler;\n",
        "@fragment fn fs_unorm(in: Out) -> @location(0) vec4<f32> {\n",
        "  let c = textureSampleLevel(src_tex, src_smp, in.uv, 0.0);\n",
        "  return vec4<f32>(c.rgb, 1.0);\n",
        "}\n",
        "fn srgb_lin(v: f32) -> f32 {\n",
        "  return select(pow((v + 0.055) / 1.055, 2.4), v / 12.92, v <= 0.04045);\n",
        "}\n",
        "@fragment fn fs_srgb(in: Out) -> @location(0) vec4<f32> {\n",
        "  let c = textureSampleLevel(src_tex, src_smp, in.uv, 0.0);\n",
        "  return vec4<f32>(srgb_lin(c.r), srgb_lin(c.g), srgb_lin(c.b), 1.0);\n",
        "}\n");
    if d.screen.space == G_SCRGB || d.screen.space == G_HDR10 {
        // Use the display transfer and primaries from Pen's decode shader
        // after scaling the picture to the visible area of the window.
        let decode = embed_file("decode.wgsl");
        let conversion = find(decode,"fn linear(");
        let fragment = find(decode,"@fragment fn fragment(");
        let body = find(decode,"  let white = decode.settings.x;");
        if conversion < 0 || fragment <= conversion || body <= fragment { return false; }
        wgsl.append(decode[conversion..fragment]);
        wgsl.append("@fragment fn fs_hdr(in: Out) -> @location(0) vec4f {\n");
        wgsl.append("  let light = linear(textureSampleLevel(src_tex, src_smp, in.uv, 0.0).rgb);\n");
        wgsl.append("  let decode = Decode(vec4f(");
        format(wgsl,d.screen.white,", ",if d.screen.space == G_HDR10 { "1.0" } else { "0.0" },", 0.0, 0.0));\n");
        wgsl.append(decode[body..]);
        wgsl.append("struct Decode { settings: vec4f };\n");
    }
    let code = WGPUShaderSourceWGSL {
        chain: WGPUChainedStruct { sType: WGPUSType_ShaderSourceWGSL },
        code: WGPUStringView { data: gpu_address(wgsl[0]), length: wgsl.len as u64 },
    };
    let sdesc = WGPUShaderModuleDescriptor { nextInChain: gpu_address(code) };
    let shader = wgpuDeviceCreateShaderModule(d.device,sdesc);
    if shader == 0 { return false; }

    var entries: WGPUBindGroupLayoutEntry[2] = [WGPUBindGroupLayoutEntry {}; 2];
    entries[0].binding = 0;
    entries[0].visibility = WGPUShaderStage_Fragment as u64;
    entries[0].texture.sampleType = WGPUTextureSampleType_Float;
    entries[0].texture.viewDimension = WGPUTextureViewDimension_2D;
    entries[1].binding = 1;
    entries[1].visibility = WGPUShaderStage_Fragment as u64;
    entries[1].sampler.type_ = WGPUSamplerBindingType_Filtering;
    let ldesc = WGPUBindGroupLayoutDescriptor { entryCount: 2, entries: gpu_address(entries[0]) };
    d.blit_layout = wgpuDeviceCreateBindGroupLayout(d.device,ldesc);
    if d.blit_layout == 0 { wgpuShaderModuleRelease(shader); return false; }

    let pldesc = WGPUPipelineLayoutDescriptor { bindGroupLayoutCount: 1, bindGroupLayouts: gpu_address(d.blit_layout) };
    let playout = wgpuDeviceCreatePipelineLayout(d.device,pldesc);
    if playout == 0 { wgpuShaderModuleRelease(shader); return false; }

    let s_desc = WGPUSamplerDescriptor {
        addressModeU: WGPUAddressMode_ClampToEdge,
        addressModeV: WGPUAddressMode_ClampToEdge,
        addressModeW: WGPUAddressMode_ClampToEdge,
        minFilter: WGPUFilterMode_Linear,
        magFilter: WGPUFilterMode_Linear,
        mipmapFilter: WGPUFilterMode_Linear,
        lodMaxClamp: 1.0,
        maxAnisotropy: 1,
    };
    d.blit_sampler = wgpuDeviceCreateSampler(d.device,s_desc);

    let vs_name: const u8[:] = "vs";
    let is_srgb = d.surface_format == WGPUTextureFormat_BGRA8UnormSrgb ||
                  d.surface_format == WGPUTextureFormat_RGBA8UnormSrgb;
    let fs_name: const u8[:] = if d.screen.space >= G_SCRGB { "fs_hdr" }
                               else if is_srgb { "fs_srgb" } else { "fs_unorm" };
    let target = WGPUColorTargetState {
        format: d.surface_format,
        writeMask: WGPUColorWriteMask_All as u64,
    };
    let frag = WGPUFragmentState {
        module_: shader,
        entryPoint: WGPUStringView { data: gpu_address(fs_name[0]), length: fs_name.len as u64 },
        targetCount: 1,
        targets: gpu_address(target),
    };
    var pdesc = WGPURenderPipelineDescriptor {
        layout: playout,
        fragment: gpu_address(frag),
    };
    pdesc.vertex.module_ = shader;
    pdesc.vertex.entryPoint = WGPUStringView { data: gpu_address(vs_name[0]), length: vs_name.len as u64 };
    pdesc.primitive.topology = WGPUPrimitiveTopology_TriangleList;
    pdesc.primitive.cullMode = WGPUCullMode_None;
    pdesc.primitive.frontFace = WGPUFrontFace_CCW;
    pdesc.multisample.count = 1;
    pdesc.multisample.mask = 0xffffffff;
    d.blit_pipeline = wgpuDeviceCreateRenderPipeline(d.device,pdesc);
    wgpuPipelineLayoutRelease(playout);
    wgpuShaderModuleRelease(shader);
    return d.blit_pipeline != 0 && d.blit_sampler != 0 && d.error == 0;
}

fn gpu_surface_init(d: GpuDevice&) -> bool {
    if !gpu_surface_pipeline(d) { return false; }
    gpu_surface_configure(d,d.surface_w,d.surface_h);
    return d.surface_configured && d.error == 0;
}

fn gpu_surface_close(d: GpuDevice&) {
    d.screen = GpuDisplay {};
    if d.upload_view != 0 { wgpuTextureViewRelease(d.upload_view); d.upload_view = 0; }
    if d.upload_tex != 0 { wgpuTextureRelease(d.upload_tex); d.upload_tex = 0; }
    if d.blit_pipeline != 0 { wgpuRenderPipelineRelease(d.blit_pipeline); d.blit_pipeline = 0; }
    if d.blit_sampler != 0 { wgpuSamplerRelease(d.blit_sampler); d.blit_sampler = 0; }
    if d.blit_layout != 0 { wgpuBindGroupLayoutRelease(d.blit_layout); d.blit_layout = 0; }
    if d.surface != 0 {
        if d.surface_configured { wgpuSurfaceUnconfigure(d.surface); d.surface_configured = false; }
        wgpuSurfaceRelease(d.surface);
        d.surface = 0;
    }
}

fn gpu_surface_present_view(d: GpuDevice&, src_view: u64, logical_w: u32, logical_h: u32, win_w: u32, win_h: u32) -> bool {
    if d.surface == 0 || d.device == 0 || d.blit_pipeline == 0 || src_view == 0 || win_w == 0 || win_h == 0 {
        return false;
    }
    if !d.surface_configured || d.surface_w != win_w || d.surface_h != win_h {
        gpu_surface_configure(d,win_w,win_h);
    }
    var stex = WGPUSurfaceTexture {};
    wgpuSurfaceGetCurrentTexture(d.surface,stex);
    if stex.status == WGPUSurfaceGetCurrentTextureStatus_Outdated ||
       stex.status == WGPUSurfaceGetCurrentTextureStatus_Lost {
        if stex.texture != 0 { wgpuTextureRelease(stex.texture); }
        gpu_surface_configure(d,win_w,win_h);
        stex = WGPUSurfaceTexture {};
        wgpuSurfaceGetCurrentTexture(d.surface,stex);
    }
    if (stex.status != WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal &&
        stex.status != WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal) || stex.texture == 0 {
        if stex.texture != 0 { wgpuTextureRelease(stex.texture); }
        return false;
    }
    let vdesc = WGPUTextureViewDescriptor {
        format: d.surface_format,
        dimension: WGPUTextureViewDimension_2D,
        aspect: WGPUTextureAspect_All,
        mipLevelCount: 1,
        arrayLayerCount: 1,
    };
    let sview = wgpuTextureCreateView(stex.texture,vdesc);
    if sview == 0 {
        wgpuTextureRelease(stex.texture);
        return false;
    }
    var entries: WGPUBindGroupEntry[2] = [WGPUBindGroupEntry {}; 2];
    entries[0].binding = 0;
    entries[0].textureView = src_view;
    entries[1].binding = 1;
    entries[1].sampler = d.blit_sampler;
    let gdesc = WGPUBindGroupDescriptor {
        layout: d.blit_layout,
        entryCount: 2,
        entries: gpu_address(entries[0]),
    };
    let group = wgpuDeviceCreateBindGroup(d.device,gdesc);
    let enc = wgpuDeviceCreateCommandEncoder(d.device,0);
    if group == 0 || enc == 0 {
        if enc != 0 { wgpuCommandEncoderRelease(enc); }
        if group != 0 { wgpuBindGroupRelease(group); }
        wgpuTextureViewRelease(sview);
        wgpuTextureRelease(stex.texture);
        return false;
    }
    var color = WGPURenderPassColorAttachment {
        view: sview,
        depthSlice: 0xffffffff,
        loadOp: WGPULoadOp_Clear,
        storeOp: WGPUStoreOp_Store,
        clearValue: WGPUColor { r: 0.0, g: 0.0, b: 0.0, a: 1.0 },
    };
    let rdesc = WGPURenderPassDescriptor {
        colorAttachmentCount: 1,
        colorAttachments: gpu_address(color),
    };
    let pass = wgpuCommandEncoderBeginRenderPass(enc,rdesc);
    if pass != 0 {
        // Aspect-preserving letterbox matching SDL_RenderSetLogicalSize.
        var vx: f32 = 0.0;
        var vy: f32 = 0.0;
        var vw: f32 = win_w as f32;
        var vh: f32 = win_h as f32;
        if logical_w > 0 && logical_h > 0 && (win_w != logical_w || win_h != logical_h) {
            let sx = (win_w as f64) / (logical_w as f64);
            let sy = (win_h as f64) / (logical_h as f64);
            let sc = min(sx,sy);
            vw = ((logical_w as f64)*sc) as! f32;
            vh = ((logical_h as f64)*sc) as! f32;
            vx = (((win_w as f32) - vw) * 0.5);
            vy = (((win_h as f32) - vh) * 0.5);
        }
        wgpuRenderPassEncoderSetViewport(pass,vx,vy,vw,vh,0.0,1.0);
        wgpuRenderPassEncoderSetPipeline(pass,d.blit_pipeline);
        wgpuRenderPassEncoderSetBindGroup(pass,0,group,0,0);
        wgpuRenderPassEncoderDraw(pass,3,1,0,0);
        wgpuRenderPassEncoderEnd(pass);
        wgpuRenderPassEncoderRelease(pass);
    }
    let cmd = wgpuCommandEncoderFinish(enc,0);
    wgpuCommandEncoderRelease(enc);
    if cmd != 0 {
        if d.error == 0 { wgpuQueueSubmit(d.queue,1,cmd); }
        wgpuCommandBufferRelease(cmd);
    }
    wgpuBindGroupRelease(group);
    wgpuTextureViewRelease(sview);
    let presented = d.error == 0 && wgpuSurfacePresent(d.surface) == WGPUStatus_Success;
    wgpuTextureRelease(stex.texture);
    if presented { d.presented_count += 1; }
    return presented;
}

fn gpu_surface_present_id(d: GpuDevice&, logical_w: u32, logical_h: u32, win_w: u32, win_h: u32) -> bool {
    if d.present_id == 0 || (d.present_id as i64) >= d.objects.len { return false; }
    let obj = d.objects[d.present_id as i64];
    if obj.kind != G_TEXTURE || obj.view == 0 { return false; }
    return gpu_surface_present_view(d,obj.view,logical_w,logical_h,win_w,win_h);
}

fn gpu_surface_present_rgba(d: GpuDevice&, pixels: const u8[:], logical_w: u32, logical_h: u32, win_w: u32, win_h: u32) -> bool {
    if d.surface == 0 || d.device == 0 || logical_w == 0 || logical_h == 0 { return false; }
    let expected = (logical_w as i64)*(logical_h as i64)*4;
    if pixels.len != expected { return false; }
    if d.upload_tex == 0 || d.upload_w != logical_w || d.upload_h != logical_h {
        if d.upload_view != 0 { wgpuTextureViewRelease(d.upload_view); d.upload_view = 0; }
        if d.upload_tex != 0 { wgpuTextureRelease(d.upload_tex); d.upload_tex = 0; }
        var tdesc = WGPUTextureDescriptor {
            usage: (WGPUTextureUsage_CopyDst | WGPUTextureUsage_TextureBinding) as u64,
            dimension: WGPUTextureDimension_2D,
            format: WGPUTextureFormat_RGBA8Unorm,
            mipLevelCount: 1,
            sampleCount: 1,
        };
        tdesc.size.width = logical_w;
        tdesc.size.height = logical_h;
        tdesc.size.depthOrArrayLayers = 1;
        d.upload_tex = wgpuDeviceCreateTexture(d.device,tdesc);
        if d.upload_tex == 0 { return false; }
        let vdesc = WGPUTextureViewDescriptor {
            format: WGPUTextureFormat_RGBA8Unorm,
            dimension: WGPUTextureViewDimension_2D,
            aspect: WGPUTextureAspect_All,
            mipLevelCount: 1,
            arrayLayerCount: 1,
        };
        d.upload_view = wgpuTextureCreateView(d.upload_tex,vdesc);
        if d.upload_view == 0 { return false; }
        d.upload_w = logical_w;
        d.upload_h = logical_h;
    }
    let dst = WGPUTexelCopyTextureInfo { texture: d.upload_tex, aspect: WGPUTextureAspect_All };
    let layout = WGPUTexelCopyBufferLayout { bytesPerRow: logical_w*4, rowsPerImage: logical_h };
    let extent = WGPUExtent3D { width: logical_w, height: logical_h, depthOrArrayLayers: 1 };
    wgpuQueueWriteTexture(d.queue,dst,pixels[0],pixels.len as u64,layout,extent);
    return gpu_surface_present_view(d,d.upload_view,logical_w,logical_h,win_w,win_h);
}

fn gpu_device_open(d: GpuDevice&, startup: bool) -> bool {
    gpu_init_callbacks(0,0);
    d.callbacks = dlopen("libpen-gpu-callbacks.so\0"[0],2);
    if d.callbacks == 0 { return false; }
    d.on_map = dlsym(d.callbacks,"pen_gpu_map\0"[0]);
    let request = dlsym(d.callbacks,"pen_gpu_request\0"[0]);
    let error = dlsym(d.callbacks,"pen_gpu_error\0"[0]);
    if request == 0 || error == 0 || d.on_map == 0 { return false; }
    var setting: u8[>..] = [];
    d.compiler_limit = clamp(hardware_threads()-1,0,d.compiler_threads.len);
    if env("PEN_GPU_WORKERS",setting) {
        let n,valid = parse_int(setting);
        if valid { d.compiler_limit = clamp(n,0,d.compiler_threads.len); }
    }
    d.instance = wgpuCreateInstance(0);
    if d.instance == 0 { return false; }
    if d.window_sub != 0 { d.surface = gpu_create_surface(d); }

    var result: u64[2] = [0;2];
    var software: u8[>..] = [];
    let fallback = env("PEN_SOFTWARE",software) && software[..] == "1";
    var backend: u8[>..] = [];
    let _ = env("WGPU_BACKEND",backend);
    let preferred = if backend[..] == "metal" { WGPUBackendType_Metal }
                    else if backend[..] == "dx12" { WGPUBackendType_D3D12 }
                    else if backend[..] == "vulkan" { WGPUBackendType_Vulkan }
                    else { WGPUBackendType_Undefined };
    var opts = WGPURequestAdapterOptions {
        forceFallbackAdapter: if fallback { 1 } else { 0 },
        powerPreference: WGPUPowerPreference_HighPerformance,
        backendType: preferred,
        compatibleSurface: d.surface,
    };
    let cb = WGPURequestAdapterCallbackInfo {
        mode: WGPUCallbackMode_AllowSpontaneous, callback: request, userdata1: gpu_address(result[0]),
    };
    let _ = wgpuInstanceRequestAdapter(d.instance,opts,cb);
    if d.surface != 0 {
        var surface_ok = result[0] == WGPURequestAdapterStatus_Success && result[1] != 0;
        if surface_ok {
            d.adapter = result[1];
            surface_ok = gpu_surface_choose_caps(d);
            if !surface_ok {
                wgpuAdapterRelease(d.adapter);
                d.adapter = 0;
            }
        }
        if !surface_ok {
            // Fall back to headless adapter + SDL window upload when WSI cannot present
            // (for example Mesa lavapipe on Xvfb without DRI3 or SDL_VIDEODRIVER=dummy).
            wgpuSurfaceRelease(d.surface);
            d.surface = 0;
            result[0] = 0;
            result[1] = 0;
            opts.compatibleSurface = 0;
            let _ = wgpuInstanceRequestAdapter(d.instance,opts,cb);
        }
    }
    if d.adapter == 0 {
        if result[0] != WGPURequestAdapterStatus_Success || result[1] == 0 { return false; }
        d.adapter = result[1];
    }
    if startup { send_word(1); }

    var limits = WGPULimits {};
    if wgpuAdapterGetLimits(d.adapter,limits) != WGPUStatus_Success { return false; }
    d.storage_budget = min(G_STORAGE_BUDGET as u64,min(limits.maxStorageBufferBindingSize,limits.maxBufferSize)) as u32;
    let compression: u32[3] = [WGPUFeatureName_TextureCompressionBC,WGPUFeatureName_TextureCompressionASTC,
                               WGPUFeatureName_TextureCompressionETC2];
    var required: u32[8] = [0; 8];
    var count: i64 = 0;
    for feature,i in compression {
        if wgpuAdapterHasFeature(d.adapter,feature) != 0 {
            d.features |= KTX_FAMILIES[i];
            required[count] = feature;
            count += 1;
        }
    }
    var multi: u8[>..] = [];
    if wgpuAdapterHasFeature(d.adapter,WGPUNativeFeature_MultiDrawIndirectCount) != 0 &&
       !(env("PEN_GPU_MULTI_DRAW",multi) && multi[..] == "0") {
        required[count] = WGPUNativeFeature_MultiDrawIndirectCount;
        count += 1;
        d.features |= G_FEATURE_MULTI_DRAW;
    }
    var ray: u8[>..] = [];
    if wgpuAdapterHasFeature(d.adapter,NATIVE_RAY_QUERY) != 0 &&
       !(env("PEN_GPU_RAY_QUERY",ray) && ray[..] == "0") {
        required[count] = NATIVE_RAY_QUERY;
        count += 1;
        d.features |= G_FEATURE_RAY_QUERY;
    }
    var info = WGPUAdapterInfo {};
    if wgpuAdapterGetInfo(d.adapter,info) == WGPUStatus_Success {
        if info.backendType == WGPUBackendType_D3D12 { d.features |= G_FEATURE_CLIP_W; }
        if wgpuAdapterHasFeature(d.adapter,WGPUNativeFeature_PipelineCache) != 0 &&
           gpu_cache_supported() && gpu_cache_path(d.cache,info) {
            required[count] = WGPUNativeFeature_PipelineCache;
            count += 1;
        }
        wgpuAdapterInfoFreeMembers(info);
    }
    let timestamps = wgpuAdapterHasFeature(d.adapter,WGPUFeatureName_TimestampQuery) != 0 &&
                     wgpuAdapterHasFeature(d.adapter,WGPUNativeFeature_TimestampQueryInsideEncoders) != 0;
    if timestamps {
        required[count] = WGPUFeatureName_TimestampQuery;
        required[count+1] = WGPUNativeFeature_TimestampQueryInsideEncoders;
        count += 2;
    }
    var trace: u8[>..] = [];
    // A non-null second userdata pointer enables tracing. Read the
    // environment once here, outside the WebGPU error callback.
    let debug = if env("PEN_GPU_BACKTRACE",trace) { gpu_address(d.error) } else { 0 as u64 };
    let desc = WGPUDeviceDescriptor {
        requiredFeatureCount: count as u64,
        requiredFeatures: gpu_address(required[0]),
        requiredLimits: gpu_address(limits),
        uncapturedErrorCallbackInfo: WGPUUncapturedErrorCallbackInfo { callback: error, userdata1: gpu_address(d.error), userdata2: debug },
    };
    result[0] = 0;
    result[1] = 0;
    let device_cb = WGPURequestDeviceCallbackInfo {
        mode: WGPUCallbackMode_AllowSpontaneous, callback: request, userdata1: gpu_address(result[0]),
    };
    let _ = wgpuAdapterRequestDevice(d.adapter,desc,device_cb);
    if result[0] != WGPURequestDeviceStatus_Success || result[1] == 0 { return false; }
    d.device = result[1];
    if d.cache.path.len != 0 { gpu_cache_open(d.cache,d.device); }
    if startup { send_word(2); }
    d.queue = wgpuDeviceGetQueue(d.device);
    if timestamps && d.queue != 0 { d.period = wgpuQueueGetTimestampPeriod(d.queue); }
    d.objects.push(DeviceResource {});
    if d.queue == 0 { return false; }
    if d.surface != 0 && !gpu_surface_init(d) {
        gpu_surface_close(d);
        d.error = 0;
    }
    return true;
}

fn release_resource(r: DeviceResource) {
    if r.view != 0 { wgpuTextureViewRelease(r.view); }
    if r.handle == 0 { return; }
    if r.kind == G_BLAS { wgpuExtBlasRelease(r.handle); }
    if r.kind == G_TLAS { wgpuExtTlasRelease(r.handle); }
    if r.kind == G_BUFFER { wgpuBufferRelease(r.handle); }
    if r.kind == G_TEXTURE { wgpuTextureRelease(r.handle); }
    if r.kind == G_SAMPLER { wgpuSamplerRelease(r.handle); }
    if r.kind == G_SHADER { wgpuShaderModuleRelease(r.handle); }
    if r.kind == G_LAYOUT { wgpuBindGroupLayoutRelease(r.handle); }
    if r.kind == G_GROUP { wgpuBindGroupRelease(r.handle); }
    if r.kind == G_COMPUTE { wgpuComputePipelineRelease(r.handle); }
    if r.kind == G_PIPELINE { wgpuRenderPipelineRelease(r.handle); }
}

fn gpu_device_close(d: GpuDevice&) {
    let _ = gpu_compiled(d,0);
    if d.compiler_count > 0 {
        for _ in d.compiler_count { qput(PipelineWork {}); }
        for i in d.compiler_count { thread_wait(d.compiler_threads[i]); }
        d.compiler_count = 0;
    }
    opening_stop(d.opening);
    stop_loader(d.loader);
    var log: u8[>..] = [];
    if env("PEN_GPU_SURFACE_LOG",log) && log.len > 0 {
        let on: i64 = if d.surface != 0 { 1 } else { 0 };
        write_stderr(str("surface=",on," format=",d.surface_format," present_mode=",d.surface_present,
                         " readbacks=",d.readback_count," presented=",d.presented_count,
                         " queued=",d.queued_count," blas=",d.blas_builds," tlas=",d.tlas_builds,"\n"));
    }
    if d.pass != 0 { wgpuRenderPassEncoderRelease(d.pass); }
    if d.encoder != 0 { wgpuCommandEncoderRelease(d.encoder); }
    for view in d.shadows { if view.bundle != 0 { wgpuRenderBundleRelease(view.bundle); } }
    for obj in d.objects { release_resource(obj); }
    gpu_surface_close(d);
    if d.serial > 0 {
        // Drain callbacks before freeing their result words or library.
        let _ = wgpuDevicePoll(d.device,1,0);
        for sample in d.samples {
            if sample.buffer != 0 {
                if sample.status == WGPUMapAsyncStatus_Success { wgpuBufferUnmap(sample.buffer); }
                wgpuBufferRelease(sample.buffer);
            }
        }
    }
    if d.readback != 0 { wgpuBufferRelease(d.readback); }
    if d.queries != 0 { wgpuQuerySetRelease(d.queries); }
    if d.resolved != 0 { wgpuBufferRelease(d.resolved); }
    if d.queue != 0 { wgpuQueueRelease(d.queue); }
    gpu_cache_close(d.cache);
    if d.device != 0 { wgpuDeviceRelease(d.device); }
    if d.adapter != 0 { wgpuAdapterRelease(d.adapter); }
    if d.instance != 0 { wgpuInstanceRelease(d.instance); }
    if d.callbacks != 0 { let _ = dlclose(d.callbacks); }
    gpu_exit_callbacks();
}

fn next_string(r: GpuReader&) -> WGPUStringView {
    let bytes = next_blob(r);
    if bytes.len == 0 { return WGPUStringView {}; }
    return WGPUStringView { data: gpu_address(bytes[0]), length: bytes.len as u64 };
}

fn gpu_object(d: const GpuDevice&, id: u32) -> DeviceResource {
    if id == 0 || (id as i64) >= d.objects.len { abort("invalid GPU object"); }
    return d.objects[id as i64];
}

fn gpu_handle(d: const GpuDevice&, id: u32, kind: u32) -> u64 {
    let obj = gpu_object(d,id);
    if obj.kind != kind || obj.handle == 0 { abort("wrong GPU resource type"); }
    return obj.handle;
}

fn gpu_view(d: const GpuDevice&, id: u32) -> u64 {
    let obj = gpu_object(d,id);
    if obj.view == 0 { abort("missing GPU view"); }
    return obj.view;
}

fn gpu_resource(d: GpuDevice&, id: u32, res: DeviceResource) {
    if id == 0 || id >= 1048576 { abort("invalid GPU register"); }
    let at = id as i64;
    if at >= d.objects.len { d.objects.resize(at+1,DeviceResource {}); }
    // A view that no longer references this resource can be discarded
    // conservatively too. No bundle may outlive a replaced binding.
    // Never let an old completion overwrite a replacement register.
    if d.pending > 0 && d.objects[at].handle == 0 &&
       (d.objects[at].kind == G_PIPELINE || d.objects[at].kind == G_COMPUTE) {
        let _ = gpu_compiled(d,id);
    }
    var users = d.objects[at].shadow_views;
    while users != 0 {
        let i = ctz(users);
        if d.shadows[i].bundle != 0 {
            wgpuRenderBundleRelease(d.shadows[i].bundle);
            d.shadows[i].bundle = 0;
        }
        users &= users-1;
    }
    release_resource(d.objects[at]);
    d.objects[at] = res;
}

fn gpu_make_texture(d: const GpuDevice&, r: GpuReader&) -> DeviceResource {
    var desc = WGPUTextureDescriptor {};
    desc.size.width = next_word(r);
    desc.size.height = next_word(r);
    desc.size.depthOrArrayLayers = next_word(r);
    desc.mipLevelCount = next_word(r);
    desc.sampleCount = next_word(r);
    let format = next_word(r);
    let srgb = g_srgb_format(format);
    if (format&G_SRGB_VIEW) != 0 {
        desc.viewFormatCount = 1;
        desc.viewFormats = gpu_address(srgb);
    }
    desc.format = format & ~G_SRGB_VIEW;
    desc.usage = next_word(r) as u64;
    let dim = next_word(r);
    desc.dimension = if dim == G_D3 { WGPUTextureDimension_3D } else { WGPUTextureDimension_2D };
    let tex = wgpuDeviceCreateTexture(d.device,desc);
    let view_desc = WGPUTextureViewDescriptor {
        format: desc.format, dimension: dim, aspect: WGPUTextureAspect_All,
        mipLevelCount: desc.mipLevelCount,
        arrayLayerCount: if dim == G_D3 { 1 } else { desc.size.depthOrArrayLayers },
    };
    return DeviceResource { kind: G_TEXTURE, handle: tex, view: wgpuTextureCreateView(tex,view_desc) };
}

fn gpu_make_view(d: const GpuDevice&, r: GpuReader&) -> u64 {
    let tex = gpu_handle(d,next_word(r),G_TEXTURE);
    var desc = WGPUTextureViewDescriptor {};
    desc.format = next_word(r);
    desc.dimension = next_word(r);
    desc.aspect = next_word(r);
    desc.baseMipLevel = next_word(r);
    desc.mipLevelCount = next_word(r);
    desc.baseArrayLayer = next_word(r);
    desc.arrayLayerCount = next_word(r);
    return wgpuTextureCreateView(tex,desc);
}

fn gpu_make_sampler(d: const GpuDevice&, r: GpuReader&) -> u64 {
    let mode = next_word(r);
    let filter = next_word(r);
    var desc = WGPUSamplerDescriptor {
        addressModeU: mode, addressModeV: mode, addressModeW: mode,
        minFilter: filter, magFilter: filter, lodMaxClamp: 32.0,
    };
    desc.mipmapFilter = next_word(r);
    desc.compare = next_word(r);
    let quality = next_word(r);
    if quality == 0 { desc.lodMaxClamp = 0.0; }
    desc.maxAnisotropy = if quality == 0 { 1 } else { quality as! u16 };
    return wgpuDeviceCreateSampler(d.device,desc);
}

fn gpu_make_shader(d: const GpuDevice&, r: GpuReader&) -> u64 {
    let code = WGPUShaderSourceWGSL {
        chain: WGPUChainedStruct { sType: WGPUSType_ShaderSourceWGSL }, code: next_string(r),
    };
    let desc = WGPUShaderModuleDescriptor { nextInChain: gpu_address(code) };
    return wgpuDeviceCreateShaderModule(d.device,desc);
}

fn gpu_make_layout(d: const GpuDevice&, r: GpuReader&) -> u64 {
    let n = next_count(r,256);
    let acceleration = NativeTlasEntry {};
    var entries: WGPUBindGroupLayoutEntry[>..] = [];
    for _ in n {
        var entry = WGPUBindGroupLayoutEntry {};
        entry.binding = next_word(r);
        entry.visibility = next_word(r) as u64;
        let kind = next_word(r);
        let dim = next_word(r);
        let opts = next_word(r);
        if kind == G_BIND_UNIFORM || kind == G_BIND_STORAGE || kind == G_BIND_MUTABLE {
            entry.buffer.type_ = WGPUBufferBindingType_Uniform;
            if kind == G_BIND_STORAGE { entry.buffer.type_ = WGPUBufferBindingType_ReadOnlyStorage; }
            if kind == G_BIND_MUTABLE { entry.buffer.type_ = WGPUBufferBindingType_Storage; }
            entry.buffer.hasDynamicOffset = opts;
        } else if kind == G_BIND_SAMPLER || kind == G_BIND_COMPARE || kind == G_BIND_NEAREST {
            entry.sampler.type_ = WGPUSamplerBindingType_Filtering;
            if kind == G_BIND_COMPARE { entry.sampler.type_ = WGPUSamplerBindingType_Comparison; }
            if kind == G_BIND_NEAREST { entry.sampler.type_ = WGPUSamplerBindingType_NonFiltering; }
        } else if kind == G_BIND_TLAS {
            entry.nextInChain = gpu_address(acceleration.chain);
        } else if kind == G_BIND_WRITE {
            entry.storageTexture.access = WGPUStorageTextureAccess_WriteOnly;
            entry.storageTexture.format = opts;
            entry.storageTexture.viewDimension = dim;
        } else {
            entry.texture.sampleType = WGPUTextureSampleType_Float;
            if kind == G_BIND_DEPTH { entry.texture.sampleType = WGPUTextureSampleType_Depth; }
            if kind == G_BIND_FLOAT { entry.texture.sampleType = WGPUTextureSampleType_UnfilterableFloat; }
            if kind == G_BIND_UINT { entry.texture.sampleType = WGPUTextureSampleType_Uint; }
            entry.texture.viewDimension = dim;
            entry.texture.multisampled = opts;
        }
        entries.push(entry);
    }
    var desc = WGPUBindGroupLayoutDescriptor { entryCount: n as u64 };
    if n > 0 { desc.entries = gpu_address(entries[0]); }
    return wgpuDeviceCreateBindGroupLayout(d.device,desc);
}

fn gpu_make_group(d: const GpuDevice&, r: GpuReader&) -> u64 {
    let layout = gpu_handle(d,next_word(r),G_LAYOUT);
    let n = next_count(r,256);
    // Pen binds one top-level acceleration structure per group.
    var acceleration = NativeTlasEntry {};
    var entries: WGPUBindGroupEntry[>..] = [];
    for _ in n {
        var entry = WGPUBindGroupEntry {};
        entry.binding = next_word(r);
        let res = gpu_object(d,next_word(r));
        let offset = next_word(r);
        let size = next_word(r);
        if res.kind == G_BUFFER {
            entry.buffer = res.handle;
            entry.offset = offset as u64;
            entry.size = if size == 0 { 0xffffffffffffffff } else { size as u64 };
        } else if res.kind == G_TLAS {
            if acceleration.tlas != 0 { abort("duplicate acceleration structure"); }
            acceleration.tlas = res.handle;
            entry.nextInChain = gpu_address(acceleration.chain);
        } else if res.kind == G_SAMPLER { entry.sampler = res.handle; }
        else if res.view != 0 { entry.textureView = res.view; }
        else { abort("invalid group resource"); }
        entries.push(entry);
    }
    var desc = WGPUBindGroupDescriptor { layout: layout, entryCount: n as u64 };
    if n > 0 { desc.entries = gpu_address(entries[0]); }
    return wgpuDeviceCreateBindGroup(d.device,desc);
}

fn gpu_make_pipeline_layout(d: const GpuDevice&, r: GpuReader&) -> u64 {
    let count = next_count(r,16);
    var groups: u64[16] = [0;16];
    for i in count { groups[i] = gpu_handle(d,next_word(r),G_LAYOUT); }
    let desc = WGPUPipelineLayoutDescriptor { bindGroupLayoutCount: count as u64, bindGroupLayouts: gpu_address(groups[0]) };
    return wgpuDeviceCreatePipelineLayout(d.device,desc);
}

fn gpu_blend_state(mode: u32) -> WGPUBlendState {
    var comp = WGPUBlendComponent {
        operation: WGPUBlendOperation_Add,
        srcFactor: WGPUBlendFactor_One,
        dstFactor: if mode == G_ADD { WGPUBlendFactor_One } else { WGPUBlendFactor_OneMinusSrcAlpha },
    };
    if mode == G_REVEAL {
        comp.srcFactor = WGPUBlendFactor_Zero;
        comp.dstFactor = WGPUBlendFactor_OneMinusSrc;
    }
    var alpha = comp;
    if mode == G_ALPHA || mode == G_TRANSLUCENT { comp.srcFactor = WGPUBlendFactor_SrcAlpha; }
    if mode == G_MULTIPLY {
        comp.srcFactor = WGPUBlendFactor_Dst;
        comp.dstFactor = WGPUBlendFactor_Zero;
    }
    if mode == G_OPAQUE { comp.dstFactor = WGPUBlendFactor_Zero; }
    if mode == G_CONSTANT {
        comp.srcFactor = WGPUBlendFactor_Constant;
        comp.dstFactor = WGPUBlendFactor_OneMinusConstant;
    }
    if mode == G_OPAQUE || mode == G_TRANSLUCENT || mode == G_CONSTANT {
        alpha.srcFactor = WGPUBlendFactor_Zero;
        alpha.dstFactor = if mode == G_OPAQUE { WGPUBlendFactor_Zero } else { WGPUBlendFactor_One };
    }
    return WGPUBlendState { color: comp, alpha: alpha };
}

// Only numeric handles and owned data enter a compiler's private heap.
// Resolve pointers to nested WebGPU descriptors on the consuming thread.
struct PipelineWork {
    id: u32 = 0,
    kind: u32 = G_PIPELINE,
    device: u64 = 0,
    cache: PipelineCacheEntry = PipelineCacheEntry {},
    desc: WGPURenderPipelineDescriptor = WGPURenderPipelineDescriptor {},
    fragment: WGPUFragmentState = WGPUFragmentState {},
    vertex_len: i64 = 0,
    streams: WGPUVertexBufferLayout[16] = [WGPUVertexBufferLayout {};16],
    attributes: WGPUVertexAttribute[64] = [WGPUVertexAttribute {};64],
    targets: WGPUColorTargetState[8] = [WGPUColorTargetState {};8],
    blends: WGPUBlendState[8] = [WGPUBlendState {};8],
    depth: WGPUDepthStencilState = WGPUDepthStencilState { stencilReadMask: 0xffffffff, stencilWriteMask: 0xffffffff },
    names: u8[>..] = [],
}

struct PipelineResult {
    id: u32,
    handle: u64,
}

fn pipeline_build(job: PipelineWork&) -> u64 {
    if job.cache.cache != 0 { job.desc.nextInChain = gpu_address(job.cache.chain); }
    if job.vertex_len != 0 {
        job.desc.vertex.entryPoint = WGPUStringView { data:gpu_address(job.names[0]),length:job.vertex_len as u64 };
    }
    if job.kind == G_COMPUTE {
        var desc = WGPUComputePipelineDescriptor {};
        desc.compute.module_ = job.desc.vertex.module_;
        desc.compute.entryPoint = job.desc.vertex.entryPoint;
        desc.nextInChain = job.desc.nextInChain;
        desc.layout = job.desc.layout;
        let pipeline = wgpuDeviceCreateComputePipeline(job.device,desc);
        wgpuPipelineLayoutRelease(desc.layout);
        return pipeline;
    }
    if job.desc.vertex.bufferCount != 0 {
        var offset: i64 = 0;
        for i in job.desc.vertex.bufferCount as! i64 {
            let count = job.streams[i].attributeCount as! i64;
            if count > 0 { job.streams[i].attributes = gpu_address(job.attributes[offset]); }
            offset += count;
        }
        job.desc.vertex.buffers = gpu_address(job.streams[0]);
    }
    if job.depth.format != 0 { job.desc.depthStencil = gpu_address(job.depth); }
    if job.fragment.module_ != 0 {
        if job.names.len > job.vertex_len {
            job.fragment.entryPoint = WGPUStringView { data:gpu_address(job.names[job.vertex_len]),length:(job.names.len-job.vertex_len) as u64 };
        }
        for i in job.fragment.targetCount as! i64 {
            if job.blends[i].color.operation != 0 { job.targets[i].blend = gpu_address(job.blends[i]); }
        }
        if job.fragment.targetCount != 0 { job.fragment.targets = gpu_address(job.targets[0]); }
        job.desc.fragment = gpu_address(job.fragment);
    }
    let pipeline = wgpuDeviceCreateRenderPipeline(job.device,job.desc);
    wgpuPipelineLayoutRelease(job.desc.layout);
    return pipeline;
}

thread_fn pipeline_worker() {
    loop {
        var job = qget<PipelineWork>();
        if job.id == 0 { return; }
        let pipeline = pipeline_build(job);
        wgpuShaderModuleRelease(job.desc.vertex.module_);
        if job.fragment.module_ != 0 { wgpuShaderModuleRelease(job.fragment.module_); }
        qput(PipelineResult {job.id,pipeline});
    }
}

// Only this thread touches the register table. Each reply consumes one
// outstanding registration, including on failure. A zero request drains
// the whole batch before reading the callback error or releasing resources.
fn gpu_compiled(d: GpuDevice&, requested: u32) -> bool {
    while d.pending > 0 {
        if requested != 0 && gpu_object(d,requested).handle != 0 { break; }
        let reply = qget<PipelineResult>();
        d.pending -= 1;
        d.objects[reply.id as i64].handle = reply.handle;
        if reply.handle == 0 { d.compiler_failed = true; }
    }
    return !d.compiler_failed && (d.pending > 0 || d.error == 0);
}

fn gpu_render_state(d: const GpuDevice&, r: GpuReader&, job: PipelineWork&) {
    let fs = next_word(r);
    if fs != 0 {
        job.fragment.module_ = gpu_handle(d,fs,G_SHADER);
        job.names.append(next_blob(r));
    }
    job.desc.layout = gpu_make_pipeline_layout(d,r);
    let buffers = next_count(r,16);
    var num: i64 = 0;
    for i in buffers {
        job.streams[i].stepMode = next_word(r);
        job.streams[i].arrayStride = next_word(r) as u64;
        let n = next_count(r,64-num);
        job.streams[i].attributeCount = n as u64;
        for _ in n {
            job.attributes[num].format = next_word(r);
            job.attributes[num].offset = next_word(r) as u64;
            job.attributes[num].shaderLocation = next_word(r);
            num += 1;
        }
    }
    job.desc.vertex.bufferCount = buffers as u64;
    job.desc.primitive.topology = next_word(r);
    job.desc.primitive.cullMode = next_word(r);
    job.desc.primitive.frontFace = next_word(r);
    job.desc.multisample.count = next_word(r);
    job.desc.multisample.mask = 0xffffffff;
    job.depth.format = next_word(r);
    if job.depth.format != 0 {
        let comparison = next_word(r);
        job.depth.depthCompare = comparison&255;
        let mask = comparison>>G_STENCIL_SHIFT;
        job.depth.depthWriteEnabled = next_word(r);
        job.depth.depthBias = next_word(r) as! i32;
        job.depth.depthBiasSlopeScale = next_float(r);
        job.depth.depthBiasClamp = next_float(r);
        if job.depth.format == G_DEPTH_STENCIL {
            job.depth.stencilFront = WGPUStencilFaceState {
                compare: WGPUCompareFunction_Always,
                failOp: WGPUStencilOperation_Keep, depthFailOp: WGPUStencilOperation_Keep,
                passOp: if job.depth.depthWriteEnabled == 1 { WGPUStencilOperation_Replace } else { WGPUStencilOperation_Keep } };
            if mask != 0 {
                job.depth.stencilReadMask = mask;
                job.depth.stencilWriteMask = 0;
                job.depth.stencilFront.compare = WGPUCompareFunction_Equal;
                job.depth.stencilFront.passOp = WGPUStencilOperation_Keep;
            }
            job.depth.stencilBack = job.depth.stencilFront;
        }
    }
    let colors = next_count(r,8);
    for i in colors {
        job.targets[i].format = next_word(r);
        let mode = next_word(r);
        if mode != G_REPLACE {
            job.blends[i] = gpu_blend_state(mode);
        }
        job.targets[i].writeMask = next_word(r) as u64;
    }
    job.fragment.targetCount = colors as u64;
}

fn gpu_make_pipeline(d: GpuDevice&, id: u32, kind: u32, r: GpuReader&) -> bool {
    if d.pending >= 32 && !gpu_compiled(d,0) { return false; }
    var job = PipelineWork { id: id, kind: kind, device: d.device, cache: d.cache.entry };
    job.desc.vertex.module_ = gpu_handle(d,next_word(r),G_SHADER);
    job.names.append(next_blob(r));
    job.vertex_len = job.names.len;
    if kind == G_PIPELINE { gpu_render_state(d,r,job); }
    else { job.desc.layout = gpu_make_pipeline_layout(d,r); }
    d.cache.dirty = true;
    if d.compiler_limit == 0 {
        let handle = pipeline_build(job);
        gpu_resource(d,id,DeviceResource {kind:job.kind,handle:handle});
        return handle != 0;
    }
    if d.compiler_count == 0 {
        d.compiler_count = d.compiler_limit;
        for i in d.compiler_count { d.compiler_threads[i] = thread_spawn(pipeline_worker); }
    }
    // A following command may immediately replace either shader. Keep
    // both alive until the worker has finished with the pipeline layout.
    wgpuShaderModuleAddRef(job.desc.vertex.module_);
    if job.fragment.module_ != 0 { wgpuShaderModuleAddRef(job.fragment.module_); }
    gpu_resource(d,id,DeviceResource { kind: job.kind });
    d.pending += 1;
    qput(job);
    return true;
}

fn gpu_dispatch(d: GpuDevice&, r: GpuReader&, batch: bool) -> bool {
    if d.pass != 0 { return false; }
    let pipe_id = next_word(r);
    if d.pending > 0 && !gpu_compiled(d,pipe_id) { return false; }
    let pipeline = gpu_handle(d,pipe_id,G_COMPUTE);
    let pass = wgpuCommandEncoderBeginComputePass(d.encoder,0);
    if pass == 0 { return false; }
    wgpuComputePassEncoderSetPipeline(pass,pipeline);
    if batch {
        for _ in next_count(r,(r.bytes.len-r.pos)/8) {
            let group = gpu_handle(d,next_word(r),G_GROUP);
            wgpuComputePassEncoderSetBindGroup(pass,0,group,0,0);
            wgpuComputePassEncoderDispatchWorkgroups(pass,next_word(r),1,1);
        }
    } else {
        let count = next_count(r,16);
        for i in count {
            let group = gpu_handle(d,next_word(r),G_GROUP);
            wgpuComputePassEncoderSetBindGroup(pass,i as u32,group,0,0);
        }
        let x = next_word(r);
        let y = next_word(r);
        let z = next_word(r);
        wgpuComputePassEncoderDispatchWorkgroups(pass,x,y,z);
    }
    wgpuComputePassEncoderEnd(pass);
    wgpuComputePassEncoderRelease(pass);
    return true;
}

fn gpu_acceleration(d: GpuDevice&, r: GpuReader&, op: u32) -> bool {
    if (d.features&G_FEATURE_RAY_QUERY) == 0 || d.pass != 0 { return false; }
    let id = next_word(r);
    if op == G_BLAS {
        let buffer = gpu_handle(d,next_word(r),G_BUFFER);
        let first = next_word(r);
        let vertices = next_word(r);
        let blas = wgpuExtDeviceCreateTriangleBlas(d.device,vertices,FAST_TRACE,OPAQUE_GEOMETRY);
        if blas == 0 { return false; }
        gpu_resource(d,id,DeviceResource {kind: G_BLAS,handle: blas});
        d.blas_builds += 1;
        return wgpuExtCommandEncoderBuildTriangleBlas(d.encoder,blas,buffer,first,12);
    }
    let n = next_count(r,1048576);
    if n == 0 { return false; }
    var placements: NativePlacement[>..] = [];
    placements.resize(n,NativePlacement {});
    for &item,i in placements {
        item.blas = gpu_handle(d,next_word(r),G_BLAS);
        item.index = i as u32;
        for &v in item.transform { v = next_float(r); }
    }
    var obj = DeviceResource {};
    if (id as i64) < d.objects.len { obj = gpu_object(d,id); }
    if obj.kind != G_TLAS || obj.capacity < n {
        var capacity: u32 = 64;
        while capacity < n { capacity *= 2; }
        let tlas = wgpuExtDeviceCreateTlas(d.device,capacity,FAST_TRACE);
        if tlas == 0 { return false; }
        obj = DeviceResource {kind: G_TLAS,handle: tlas,capacity: capacity};
        gpu_resource(d,id,obj);
    }
    d.tlas_builds += 1;
    return wgpuExtCommandEncoderBuildTlas(d.encoder,obj.handle,placements[0],n as u32);
}

fn gpu_create(d: GpuDevice&, r: GpuReader&, op: u32) -> bool {
    let id = next_word(r);
    var obj = DeviceResource { kind: op };
    if op == G_BUFFER {
        let size = next_word(r) as u64;
        let usage = next_word(r) | WGPUBufferUsage_CopyDst;
        let desc = WGPUBufferDescriptor { usage: usage as u64, size: size };
        obj.handle = wgpuDeviceCreateBuffer(d.device,desc);
    } else if op == G_TEXTURE { obj = gpu_make_texture(d,r); }
    else if op == G_VIEW { obj.view = gpu_make_view(d,r); }
    else if op == G_SAMPLER { obj.handle = gpu_make_sampler(d,r); }
    else if op == G_SHADER { obj.handle = gpu_make_shader(d,r); }
    else if op == G_LAYOUT { obj.handle = gpu_make_layout(d,r); }
    else if op == G_GROUP { obj.handle = gpu_make_group(d,r); }
    else if op == G_COMPUTE || op == G_PIPELINE { return gpu_make_pipeline(d,id,op,r); }
    else { return false; }
    gpu_resource(d,id,obj);
    return obj.handle != 0 || obj.view != 0;
}

fn gpu_write_texels(d: const GpuDevice&, r: GpuReader&) {
    var dest = WGPUTexelCopyTextureInfo { aspect: WGPUTextureAspect_All };
    dest.texture = gpu_handle(d,next_word(r),G_TEXTURE);
    dest.mipLevel = next_word(r);
    dest.origin.z = next_word(r);
    dest.origin.x = next_word(r);
    dest.origin.y = next_word(r);
    var size = WGPUExtent3D { depthOrArrayLayers: 1 };
    size.width = next_word(r);
    size.height = next_word(r);
    let stride = next_word(r);
    let data = next_blob(r);
    let layout = WGPUTexelCopyBufferLayout { bytesPerRow: stride, rowsPerImage: size.height };
    if data.len > 0 { wgpuQueueWriteTexture(d.queue,dest,data[0],data.len as u64,layout,size); }
}

fn gpu_staged_texture(d: const GpuDevice&, stage: StagedTexture&, id: u32) -> bool {
    let tex = stage.tex;
    stage.tex.levels = 0;
    if tex.levels == 0 { return false; }
    var dest = WGPUTexelCopyTextureInfo { texture: gpu_handle(d,id,G_TEXTURE), aspect: WGPUTextureAspect_All };
    for level in tex.levels {
        let side,w,h,stride = texel_layout(tex,level);
        let start = tex.offsets[level];
        if start+stride*h > stage.pixels.len { return false; }
        dest.mipLevel = level as u32;
        let size = WGPUExtent3D { width: w as u32, height: (h*side) as u32, depthOrArrayLayers: 1 };
        let layout = WGPUTexelCopyBufferLayout { bytesPerRow: stride as u32, rowsPerImage: size.height };
        wgpuQueueWriteTexture(d.queue,dest,stage.pixels[start],(stride*h) as u64,layout,size);
    }
    return true;
}

fn gpu_begin_pass(d: GpuDevice&, r: GpuReader&) -> bool {
    if d.pass != 0 { return false; }
    let count = next_count(r,8);
    var colors: WGPURenderPassColorAttachment[8] = [WGPURenderPassColorAttachment {};8];
    var desc = WGPURenderPassDescriptor { colorAttachmentCount: count as u64 };
    for i in count {
        colors[i].view = gpu_view(d,next_word(r));
        colors[i].depthSlice = 0xffffffff;
        let resolve = next_word(r);
        if resolve != 0 { colors[i].resolveTarget = gpu_view(d,resolve); }
        colors[i].loadOp = next_word(r);
        colors[i].storeOp = WGPUStoreOp_Store;
        colors[i].clearValue.r = next_float(r);
        colors[i].clearValue.g = next_float(r);
        colors[i].clearValue.b = next_float(r);
        colors[i].clearValue.a = next_float(r);
    }
    if count > 0 { desc.colorAttachments = gpu_address(colors[0]); }
    let z = next_word(r);
    var depth = WGPURenderPassDepthStencilAttachment {};
    if z != 0 {
        depth.view = gpu_view(d,z);
        depth.depthLoadOp = next_word(r);
        if depth.depthLoadOp == G_READ_ONLY {
            depth.depthReadOnly = 1;
            depth.depthLoadOp = 0;
        } else { depth.depthStoreOp = WGPUStoreOp_Store; }
        depth.depthClearValue = next_float(r);
        depth.stencilLoadOp = next_word(r);
        if depth.stencilLoadOp == G_READ_ONLY {
            depth.stencilReadOnly = 1;
            depth.stencilLoadOp = 0;
        } else if depth.stencilLoadOp != 0 { depth.stencilStoreOp = WGPUStoreOp_Store; }
        desc.depthStencilAttachment = gpu_address(depth);
    }
    d.pass = wgpuCommandEncoderBeginRenderPass(d.encoder,desc);
    return d.pass != 0;
}

// A depth bundle holds references to its pipeline, bind groups and buffers.
// In-place uploads change the data read on the next execution. Replacing a
// register invalidates every view that used the old native object.
fn shadow_object(d: GpuDevice&, id: u32, kind: u32, bit: u64) -> u64 {
    let handle = gpu_handle(d,id,kind);
    d.objects[id as i64].shadow_views |= bit;
    return handle;
}

fn shadow_encode(d: GpuDevice&, r: GpuReader&, encoder: u64, bit: u64, draws: i64&) -> bool {
    while r.pos < r.bytes.len {
        let op = next_word(r);
        if op == G_END { return true; }
        if op == G_SET_PIPELINE {
            let pipe_id = next_word(r);
            if d.pending > 0 && !gpu_compiled(d,pipe_id) { return false; }
            wgpuRenderBundleEncoderSetPipeline(encoder,shadow_object(d,pipe_id,G_PIPELINE,bit));
        } else if op == G_SET_GROUP {
            let group = next_word(r);
            let id = shadow_object(d,next_word(r),G_GROUP,bit);
            let count = next_count(r,1);
            var offset: u32 = 0;
            var ptr: u64 = 0;
            if count > 0 { offset = next_word(r); ptr = gpu_address(offset); }
            wgpuRenderBundleEncoderSetBindGroup(encoder,group,id,count as u64,ptr);
        } else if op == G_VERTEX || op == G_INDEX {
            let index = next_word(r);
            let buffer = shadow_object(d,next_word(r),G_BUFFER,bit);
            let offset = next_word(r) as u64;
            let size = next_word(r) as u64;
            if op == G_INDEX { wgpuRenderBundleEncoderSetIndexBuffer(encoder,buffer,index,offset,size); }
            else { wgpuRenderBundleEncoderSetVertexBuffer(encoder,index,buffer,offset,size); }
        } else if op == G_DRAW_INDEXED {
            let count = next_word(r);
            let instances = next_word(r);
            let first = next_word(r);
            let start = next_word(r);
            wgpuRenderBundleEncoderDrawIndexed(encoder,count,instances,first,next_word(r) as! i32,start);
            draws += 1;
        } else if op == G_DRAW_INDEXED_INDIRECT {
            let buffer = shadow_object(d,next_word(r),G_BUFFER,bit);
            wgpuRenderBundleEncoderDrawIndexedIndirect(encoder,buffer,next_word(r) as u64);
            draws += 1;
        } else { return false; }
    }
    return false;
}

// Only the depth pass emits this bounded command set. Include G_END in
// the key so a shorter pass can never match a prefix of a longer one.
fn replay_shadow(d: GpuDevice&, r: GpuReader&) -> bool {
    let index = next_count(r,63);
    if !gpu_begin_pass(d,r) { return false; }
    let bit = (1 as u64) << (index as u64);
    let at = r.pos;
    var cached = d.shadows[index];
    if cached.bundle != 0 && cached.length <= r.bytes.len-at &&
       r.bytes[at..at+cached.length] == d.shadow_keys[cached.start..cached.start+cached.length] {
        r.pos += cached.length;
        d.submission[3] += cached.draws as f32;
    } else {
        let desc = WGPURenderBundleEncoderDescriptor { depthStencilFormat: G_DEPTH, sampleCount: 1 };
        let encoder = wgpuDeviceCreateRenderBundleEncoder(d.device,desc);
        if encoder == 0 { return false; }
        var draws: i64 = 0;
        let ok = shadow_encode(d,r,encoder,bit,draws);
        let bundle = if ok { wgpuRenderBundleEncoderFinish(encoder,0) } else { 0 };
        wgpuRenderBundleEncoderRelease(encoder);
        if bundle == 0 { return false; }
        if cached.bundle != 0 { wgpuRenderBundleRelease(cached.bundle); }
        cached.bundle = bundle;
        cached.draws = draws;
        cached.length = r.pos-at;
        if cached.length > cached.capacity {
            cached.capacity = max(2048,cached.capacity*2);
            while cached.capacity < cached.length { cached.capacity *= 2; }
            cached.start = d.shadow_keys.len;
            d.shadow_keys.resize(cached.start+cached.capacity,0);
        }
        copy_from(d.shadow_keys[cached.start..cached.start+cached.length],r.bytes[at..r.pos]);
        d.shadows[index] = cached;
        d.submission[4] += draws as f32;
    }
    wgpuRenderPassEncoderExecuteBundles(d.pass,1,cached.bundle);
    return gpu_pass_op(d,r,G_END);
}

fn gpu_pass_op(d: GpuDevice&, r: GpuReader&, op: u32) -> bool {
    if d.pass == 0 { return false; }
    if op == G_END {
        wgpuRenderPassEncoderEnd(d.pass);
        wgpuRenderPassEncoderRelease(d.pass);
        d.pass = 0;
    } else if op == G_BLEND_COLOR {
        var color = WGPUColor {};
        color.r = next_float(r);
        color.g = next_float(r);
        color.b = next_float(r);
        color.a = next_float(r);
        wgpuRenderPassEncoderSetBlendConstant(d.pass,color);
    } else if op == G_STENCIL_REFERENCE {
        wgpuRenderPassEncoderSetStencilReference(d.pass,next_word(r));
    } else if op == G_SET_PIPELINE {
        let pipe_id = next_word(r);
        if d.pending > 0 && !gpu_compiled(d,pipe_id) { return false; }
        wgpuRenderPassEncoderSetPipeline(d.pass,gpu_handle(d,pipe_id,G_PIPELINE));
    } else if op == G_SET_GROUP {
        let group = next_word(r);
        let id = gpu_handle(d,next_word(r),G_GROUP);
        let count = next_count(r,16);
        var offsets: u32[16] = [0;16];
        for i in count { offsets[i] = next_word(r); }
        var ptr: u64 = 0;
        if count > 0 { ptr = gpu_address(offsets[0]); }
        wgpuRenderPassEncoderSetBindGroup(d.pass,group,id,count as u64,ptr);
    } else if op == G_VERTEX || op == G_INDEX {
        let index = next_word(r);
        let buffer = gpu_handle(d,next_word(r),G_BUFFER);
        let offset = next_word(r) as u64;
        let size = next_word(r) as u64;
        if op == G_INDEX { wgpuRenderPassEncoderSetIndexBuffer(d.pass,buffer,index,offset,size); }
        else { wgpuRenderPassEncoderSetVertexBuffer(d.pass,index,buffer,offset,size); }
    } else if op == G_MULTI_INDEXED {
        if (d.features&G_FEATURE_MULTI_DRAW) == 0 { return false; }
        let buffer = gpu_handle(d,next_word(r),G_BUFFER);
        let counts = next_word(r);
        let limit = next_word(r);
        if counts == 0 {
            wgpuRenderPassEncoderMultiDrawIndexedIndirect(d.pass,buffer,0,limit);
        } else {
            let counters = gpu_handle(d,counts,G_BUFFER);
            wgpuRenderPassEncoderMultiDrawIndexedIndirectCount(d.pass,buffer,0,counters,0,limit);
        }
    } else if op == G_DRAW_INDEXED_INDIRECT {
        let buffer = gpu_handle(d,next_word(r),G_BUFFER);
        wgpuRenderPassEncoderDrawIndexedIndirect(d.pass,buffer,next_word(r) as u64);
    } else if op == G_DRAW || op == G_DRAW_INDEXED {
        let count = next_word(r);
        let instances = next_word(r);
        let first = next_word(r);
        let start = next_word(r);
        if op == G_DRAW { wgpuRenderPassEncoderDraw(d.pass,count,instances,first,start); }
        else { wgpuRenderPassEncoderDrawIndexed(d.pass,count,instances,first,next_word(r) as! i32,start); }
    } else if op == G_VIEWPORT {
        let x = next_float(r);
        let y = next_float(r);
        let w = next_float(r);
        let h = next_float(r);
        wgpuRenderPassEncoderSetViewport(d.pass,x,y,w,h,0.0,1.0);
    } else if op == G_SCISSOR {
        let x = next_word(r);
        let y = next_word(r);
        let w = next_word(r);
        let h = next_word(r);
        wgpuRenderPassEncoderSetScissorRect(d.pass,x,y,w,h);
    } else { return false; }
    return true;
}

fn gpu_stamp(d: GpuDevice&, section: u32) -> bool {
    if d.pass != 0 || d.marks >= d.sections.len || section >= G_TIME_COUNT ||
       (d.marks == 0) != (section == G_TOTAL_MS) { return false; }
    if d.period > 0.0 {
        if d.queries == 0 {
            let desc = WGPUQuerySetDescriptor { type_: WGPUQueryType_Timestamp, count: d.sections.len as u32 };
            d.queries = wgpuDeviceCreateQuerySet(d.device,desc);
            let buf = WGPUBufferDescriptor {
                usage: (WGPUBufferUsage_QueryResolve | WGPUBufferUsage_CopySrc) as u64,
                size: (8*d.sections.len) as u64,
            };
            d.resolved = wgpuDeviceCreateBuffer(d.device,buf);
            if d.queries == 0 || d.resolved == 0 { return false; }
        }
        wgpuCommandEncoderWriteTimestamp(d.encoder,d.queries,d.marks as u32);
    }
    d.sections[d.marks] = section;
    d.marks += 1;
    return true;
}

fn gpu_times(d: GpuDevice&, address: u64, elapsed: i64, sections: const u32[:]) {
    d.fresh = true;
    for i in d.times.len { d.times[i] = -1.0; }
    d.times[G_TOTAL_MS] = (elapsed/1000000.0) as f32;
    if d.period <= 0.0 || sections.len < 2 { return; }
    var ticks: u8[G_MARKS*8] = [0;G_MARKS*8];
    let _ = copy_pixels(ticks[0],address,(sections.len*8) as u64);
    var values: f32[G_TIME_COUNT] = [0.0;G_TIME_COUNT];
    let start = binary::u64le(ticks,0);
    var last = start;
    let scale = (d.period as f64)/1000000.0;
    for i in 1..sections.len {
        let tick = binary::u64le(ticks,i*8);
        if tick <= last { continue; }
        values[sections[i]] += (((tick-last) as f64)*scale) as f32;
        last = tick;
    }
    values[G_TOTAL_MS] = (((last-start) as f64)*scale) as f32;
    d.times = values;
}

fn gpu_submit(d: GpuDevice&) -> bool {
    let start = if d.encoding != 0 { clock_ns() } else { 0 };
    if start != 0 { d.submission[0] += ((start-d.encoding)/1000000.0) as f32; }
    let command = wgpuCommandEncoderFinish(d.encoder,0);
    wgpuCommandEncoderRelease(d.encoder);
    d.encoder = 0;
    if command == 0 { return false; }
    let finished = if start != 0 { clock_ns() } else { 0 };
    if d.error == 0 { wgpuQueueSubmit(d.queue,1,command); }
    if start != 0 {
        d.submission[1] = ((finished-start)/1000000.0) as f32;
        d.submission[2] += ((clock_ns()-finished)/1000000.0) as f32;
    }
    wgpuCommandBufferRelease(command);
    return d.error == 0;
}

// Copy timestamps to a free staging buffer. Resolves share a single
// query set and GPU buffer, ordered by command submission. The host can
// consume the last completed result while later frames are still in flight.
fn gpu_sample(d: GpuDevice&) -> bool {
    if d.serial != 0 { let _ = wgpuDevicePoll(d.device,0,0); }
    var free: i64 = -1;
    for &slot,i in d.samples {
        if slot.marks != 0 {
            if slot.status == 0 { continue; }
            if slot.status != WGPUMapAsyncStatus_Success { return false; }
            if slot.serial > d.latest {
                let ptr = wgpuBufferGetConstMappedRange(slot.buffer,0,(slot.marks*8) as u64);
                if ptr == 0 { return false; }
                gpu_times(d,ptr,0,slot.sections[..slot.marks]);
                d.latest = slot.serial;
            }
            wgpuBufferUnmap(slot.buffer);
            slot.marks = 0;
            slot.status = 0;
        }
        if free < 0 { free = i; }
    }
    if free < 0 { return gpu_submit(d); }
    if d.samples[free].buffer == 0 {
        let desc = WGPUBufferDescriptor {
            usage: (WGPUBufferUsage_MapRead | WGPUBufferUsage_CopyDst) as u64,
            size: (8*d.sections.len) as u64,
        };
        d.samples[free].buffer = wgpuDeviceCreateBuffer(d.device,desc);
        if d.samples[free].buffer == 0 { return false; }
    }
    let buffer = d.samples[free].buffer;
    let size = (d.marks*8) as u64;
    wgpuCommandEncoderResolveQuerySet(d.encoder,d.queries,0,d.marks as u32,d.resolved,0);
    wgpuCommandEncoderCopyBufferToBuffer(d.encoder,d.resolved,0,buffer,0,size);
    if !gpu_submit(d) { return false; }
    d.serial += 1;
    d.samples[free].serial = d.serial;
    d.samples[free].marks = d.marks;
    d.samples[free].sections = d.sections;
    let cb = WGPUBufferMapCallbackInfo {
        mode: WGPUCallbackMode_AllowProcessEvents, callback: d.on_map,
        userdata1: gpu_address(d.samples[free].status),
    };
    let _ = wgpuBufferMapAsync(buffer,WGPUMapMode_Read as u64,0,size,cb);
    return true;
}

// A headless frame can return only the timestamps, with no pixel copy.
fn gpu_read_picture<Read>(d: GpuDevice&, r: GpuReader&, op: u32) -> bool {
    var id: u64 = 0;
    var tex_reg: u32 = 0;
    var width: u32 = 0;
    var height: u32 = 0;
    if op != G_SUBMIT {
        tex_reg = next_word(r);
        id = gpu_handle(d,tex_reg,G_TEXTURE);
        width = next_word(r);
        height = next_word(r);
        if width == 0 || height == 0 || width > 16384 || height > 16384 { return false; }
    }
    if d.direct_present && op == G_READ {
        d.present_id = tex_reg;
        d.present_w = width;
        d.present_h = height;
        if d.marks == 0 { return gpu_submit(d); }
        width = 0;
        height = 0;
    }
    if height == 0 && d.period > 0.0 && d.marks > 0 { return gpu_sample(d); }
    if height > 0 { d.readback_count += 1; }
    let bytes: u32 = if op == G_READ_RGBA32F { 16 } else { 4 };
    let stride = (width*bytes + 255) & 0xffffff00;
    let end = (stride as u64)*(height as u64);
    let extra: u64 = if d.period > 0.0 { (d.marks*8) as u64 } else { 0 };
    let length = end + extra;
    if length == 0 {
        let start = clock_ns();
        if !gpu_submit(d) { return false; }
        let _ = wgpuDevicePoll(d.device,1,0);
        gpu_times(d,0,clock_ns()-start,d.sections[..d.marks]);
        return d.error == 0;
    }
    if extra > 0 {
        wgpuCommandEncoderResolveQuerySet(d.encoder,d.queries,0,d.marks as u32,d.resolved,0);
    }
    if d.capacity < length {
        if d.readback != 0 { wgpuBufferRelease(d.readback); }
        let desc = WGPUBufferDescriptor { usage: (WGPUBufferUsage_MapRead | WGPUBufferUsage_CopyDst) as u64, size: length };
        d.readback = wgpuDeviceCreateBuffer(d.device,desc);
        if d.readback == 0 { return false; }
        d.capacity = length;
    }
    if op != G_SUBMIT {
        var src = WGPUTexelCopyTextureInfo { texture: id, aspect: WGPUTextureAspect_All };
        if op == G_READ_RGBA32F { src.origin.y = next_word(r); }
        let dest = WGPUTexelCopyBufferInfo {
            buffer: d.readback, layout: WGPUTexelCopyBufferLayout { bytesPerRow: stride, rowsPerImage: height },
        };
        let size = WGPUExtent3D { width: width, height: height, depthOrArrayLayers: 1 };
        wgpuCommandEncoderCopyTextureToBuffer(d.encoder,src,dest,size);
    }
    if extra > 0 { wgpuCommandEncoderCopyBufferToBuffer(d.encoder,d.resolved,0,d.readback,end,extra); }
    let submitted = if d.marks > 0 { clock_ns() } else { 0 };
    if !gpu_submit(d) { return false; }
    var result: u64 = 0;
    let cb = WGPUBufferMapCallbackInfo {
        mode: WGPUCallbackMode_AllowProcessEvents, callback: d.on_map, userdata1: gpu_address(result),
    };
    let _ = wgpuBufferMapAsync(d.readback,WGPUMapMode_Read as u64,0,length,cb);
    let _ = wgpuDevicePoll(d.device,1,0);
    if result != WGPUMapAsyncStatus_Success { return false; }
    let address = wgpuBufferGetConstMappedRange(d.readback,0,length);
    let ok = address != 0;
    if ok && d.marks > 0 {
        d.latest = d.serial;
        gpu_times(d,address+end,clock_ns()-submitted,d.sections[..d.marks]);
    }
    // Consume the mapped rows synchronously. Nothing can refer to
    // this address after the buffer is unmapped, including on failure.
    let consumed = ok && (op == G_SUBMIT || Read(address,width,height,bytes,stride));
    wgpuBufferUnmap(d.readback);
    return consumed;
}

fn gpu_execute<Read>(d: GpuDevice&, input: const u8[:], finish: bool, stage: StagedTexture&) -> bool {
    var r = GpuReader { bytes: input };
    if d.encoder == 0 {
        d.encoding = 0;
        d.marks = 0;
        d.fresh = false;
        d.encoder = wgpuDeviceCreateCommandEncoder(d.device,0);
        if d.encoder == 0 { return false; }
    } else if d.encoding != 0 {
        // Exclude waiting for the host between upload chunks.
        d.encoding = clock_ns();
    }
    while r.pos < input.len {
        let op = next_word(r);
        if d.pending > 0 && (op == G_READ ||
            op == G_READ_RGBA32F || op == G_SUBMIT || op == G_CAMERA_END) && !gpu_compiled(d,0) { return false; }
        if op >= G_BUFFER && op <= G_COMPUTE {
            if !gpu_create(d,r,op) { return false; }
        } else if op == G_BLAS || op == G_TLAS {
            if !gpu_acceleration(d,r,op) { return false; }
        } else if op == G_DROP {
            gpu_resource(d,next_word(r),DeviceResource {});
        } else if op == G_UPLOAD {
            let buffer = gpu_handle(d,next_word(r),G_BUFFER);
            let offset = next_word(r);
            let data = next_blob(r);
            if data.len > 0 { wgpuQueueWriteBuffer(d.queue,buffer,offset as u64,data[0],data.len as u64); }
        } else if op == G_DECODED_TEXELS {
            if !gpu_staged_texture(d,stage,next_word(r)) { return false; }
        } else if op == G_TEXELS {
            gpu_write_texels(d,r);
        } else if op == G_DISPATCH || op == G_DISPATCH_BATCH {
            if !gpu_dispatch(d,r,op == G_DISPATCH_BATCH) { return false; }
        } else if op == G_SHADOW_PASS {
            if !replay_shadow(d,r) { return false; }
        } else if op == G_BEGIN {
            if !gpu_begin_pass(d,r) { return false; }
        } else if op == G_CLEAR_BUFFER {
            let buffer = gpu_handle(d,next_word(r),G_BUFFER);
            let offset = next_word(r);
            wgpuCommandEncoderClearBuffer(d.encoder,buffer,offset as u64,next_word(r) as u64);
        } else if op == G_COPY_BUFFER {
            let from = gpu_handle(d,next_word(r),G_BUFFER);
            let to = gpu_handle(d,next_word(r),G_BUFFER);
            let n = next_word(r);
            if from == 0 || to == 0 || from == to || d.pass != 0 || (n&3) != 0 { return false; }
            wgpuCommandEncoderCopyBufferToBuffer(d.encoder,from,0,to,0,n as u64);
        } else if op == G_COPY {
            let src = WGPUTexelCopyTextureInfo { texture: gpu_handle(d,next_word(r),G_TEXTURE), aspect: WGPUTextureAspect_All };
            var dst = WGPUTexelCopyTextureInfo { texture: gpu_handle(d,next_word(r),G_TEXTURE), aspect: WGPUTextureAspect_All };
            var size = WGPUExtent3D { depthOrArrayLayers: 1 };
            size.width = next_word(r);
            size.height = next_word(r);
            dst.origin.x = next_word(r);
            dst.origin.y = next_word(r);
            wgpuCommandEncoderCopyTextureToTexture(d.encoder,src,dst,size);
        } else if op == G_SUBMISSION {
            d.submission = [0.0;5];
            d.encoding = clock_ns();
        } else if op == G_STAMP {
            if !gpu_stamp(d,next_word(r)) { return false; }
        } else if op == G_WAIT_PREVIOUS {
            // The CPU has already encoded this picture. Wait for the previous
            // submission here so a short profile cannot outrun the GPU.
            if d.pass != 0 || d.marks == 0 { return false; }
            if d.serial > 0 {
                let start = clock_ns();
                let _ = wgpuDevicePoll(d.device,1,0);
                if d.encoding != 0 {
                    let waited = clock_ns()-start;
                    d.encoding += waited;
                    d.submission[2] += (waited/1000000.0) as f32;
                }
            }
        } else if op == G_CAMERA_END {
            if d.pass != 0 || !gpu_submit(d) { return false; }
            d.encoder = wgpuDeviceCreateCommandEncoder(d.device,0);
            if d.encoder == 0 { return false; }
            if d.encoding != 0 { d.encoding = clock_ns(); }
        } else if op == G_SUBMIT && d.marks == 0 {
            return finish && r.pos == input.len && d.pass == 0 && gpu_submit(d);
        } else if op == G_READ || op == G_READ_RGBA32F || op == G_SUBMIT {
            if !finish || d.pass != 0 || !gpu_read_picture<Read>(d,r,op) { return false; }
            return r.pos == input.len && d.error == 0;
        } else if !gpu_pass_op(d,r,op) { return false; }
        if d.compiler_failed || (d.pending == 0 && d.error != 0) { write_stderr(str("\nGPU operation ",op," at ",r.pos," failed\n")); return false; }
    }
    if d.encoding != 0 { d.submission[0] += ((clock_ns()-d.encoding)/1000000.0) as f32; }
    return !finish;
}

// A rejected trial still consumes the rest of the message. This keeps
// the following input poll aligned even if an early shader failed.
fn gpu_receive_rows<Read>(d: GpuDevice&, input: u8[>..]&, first: u32) -> bool {
    var stage = StagedTexture {};
    var header = first;
    var ok = true;
    while true {
        // Reply even when draining a rejected trial. The host needs
        // the image dimensions before it can finish sending the frame.
        if header == G_BAKE_MESH {
            if !device_clusters(input) || !read_exact(input,4) { return false; }
            header = binary::u32le(input,0);
            continue;
        }
        if header == G_DECODE_TEXTURE {
            if !stage_texture(d.loader,d.opening,input,d.features,stage) || !read_exact(input,4) { return false; }
            header = binary::u32le(input,0);
            continue;
        }
        let n = header & 0x3fffffff;
        let more = (header&G_MORE) != 0;
        if n == 0 || !read_exact(input,n as i64) { return false; }
        if ok {
            ok = gpu_execute<Read>(d,input,!more,stage);
            if d.pending != 0 && !gpu_compiled(d,0) { ok = false; }
        }
        if !more { return ok; }
        if !read_exact(input,4) { return false; }
        header = binary::u32le(input,0);
    }
    return false;
}

fn gpu_receive_present(d: GpuDevice&, input: u8[>..]&, first: u32, expect_w: u32, expect_h: u32) -> bool {
    d.direct_present = true;
    d.present_id = 0;
    d.present_w = 0;
    d.present_h = 0;
    let ok = gpu_receive_rows(d,input,first) { address,width,height,bytes,stride => false };
    d.direct_present = false;
    return ok && d.present_id != 0 && d.present_w == expect_w && d.present_h == expect_h;
}

// Transfers over the process pipe require a packed owned copy.
fn gpu_receive(d: GpuDevice&, input: u8[>..]&, output: u8[>..]&, first: u32) -> bool {
    output.clear();
    return gpu_receive_rows(d,input,first) { address,width,height,bytes,stride =>
        let packed = (width*bytes) as i64;
        let size = packed*(height as i64);
        output.resize(size,0);
        if width*bytes == stride {
            let _ = copy_pixels(output[0],address,size as u64);
        } else {
            for y in height as i64 {
                let row = address + (y as u64)*(stride as u64);
                let _ = copy_pixels(output[y*packed],row,packed as u64);
            }
        }
        true
    };
}

// Scratch registrations isolate failed shader and resource changes from
// the active picture. Reuse the same adapter, callbacks and readback buffer.
fn gpu_trial(d: GpuDevice&, input: u8[>..]&, output: u8[>..]&, size: u32) -> bool {
    var saved: DeviceResource[>..] = [];
    saved.append(d.objects);
    d.objects.clear();
    d.objects.push(DeviceResource {});
    let ok = gpu_receive(d,input,output,size);
    if d.pass != 0 {
        wgpuRenderPassEncoderEnd(d.pass);
        wgpuRenderPassEncoderRelease(d.pass);
        d.pass = 0;
    }
    if d.encoder != 0 { wgpuCommandEncoderRelease(d.encoder); d.encoder = 0; }
    for obj in d.objects { release_resource(obj); }
    d.objects.clear();
    d.objects.append(saved);
    d.error = 0;
    d.compiler_failed = false;
    return ok;
}

fn gpu_adapter(d: GpuDevice&, output: u8[>..]&, hardware: bool) {
    output.clear();
    var info = WGPUAdapterInfo {};
    if wgpuAdapterGetInfo(d.adapter,info) == WGPUStatus_Success {
        if hardware {
            binary::write_u32le(output,info.adapterType);
            binary::write_u32le(output,info.vendorID);
        }
        if info.device.data != 0 && info.device.length > 0 && info.device.length <= 4096 {
            let at = output.len;
            output.resize(at+info.device.length as i64,0);
            let _ = copy_pixels(output[at],info.device.data,info.device.length);
            if !hardware {
                if info.backendType == WGPUBackendType_Vulkan { output.append(" (Vulkan)"); }
                else if info.backendType == WGPUBackendType_D3D12 { output.append(" (Dx12)"); }
                else if info.backendType == WGPUBackendType_Metal { output.append(" (Metal)"); }
            }
        }
        wgpuAdapterInfoFreeMembers(info);
    }
    send_word(output.len as u32);
    if output.len > 0 { write_stdout(output); flush_stdout(); }
}

fn gpu_exchange(d: GpuDevice&, input: u8[>..]&, output: u8[>..]&) -> bool {
    if !read_exact(input,4) { return false; }
    let size = binary::u32le(input,0);
    if size == G_CHECK_WGSL { return device_check_wgsl(input); }
    if size >= G_CHECK_GTEX && size <= G_CHECK_SOUND { return device_check_payload(size,input); }
    if d.device == 0 && !gpu_device_open(d,size == G_QUERY_STARTUP) {
        write_stderr("cannot open a WebGPU adapter\n");
        send_word(0);
        return false;
    }
    if size == G_QUEUE_FRAME {
        if d.queued || !read_exact(input,4) { return false; }
        let first = binary::u32le(input,0);
        // Keep even a failed submission here. Sending an unsolicited word
        // could corrupt a concurrent guest reply on the same input pipe.
        d.queued = true;
        d.queued_count += 1;
        d.queue_ok = gpu_receive(d,input,output,first) && output.len == 0;
        return true;
    }
    if size == G_COLLECT_FRAME {
        let ok = d.queued && d.queue_ok;
        d.queued = false;
        send_word(if ok { 1 } else { 0 });
        if ok { gpu_write_metrics(d); flush_stdout(); }
        return true;
    }
    if size == G_BAKE_MESH { return device_clusters(input); }
    if size == G_OPEN_IMAGE {
        if !device_read_asset(input) { return false; }
        if input.len == 0 { opening_stop(d.opening); }
        else { opening_submit(d.opening,input); }
        return true;
    }
    if size == G_DECODE_MESH { return device_mesh(d.loader,input); }
    if size == G_PREPARE_MESH || size == G_PREPARE_IMAGE {
        if !device_read_asset(input) { return false; }
        send_word(start_load(d.loader,input,size == G_PREPARE_MESH));
        return true;
    }
    if size == G_EXPAND_INSTANCES { return device_instances(input); }
    if size == G_CHECK_SHADER {
        if !read_exact(input,4) { return false; }
        let length = binary::u32le(input,0) as i64;
        if length > 0x3fffffff || !read_until_size(input,length+4) { return false; }
        var reader = GpuReader {bytes: input};
        let module = gpu_make_shader(d,reader);
        let valid = module != 0 && d.error == 0;
        if module != 0 { wgpuShaderModuleRelease(module); }
        d.error = 0;
        send_word(if valid { 1 } else { 0 });
        return true;
    }
    if size == G_QUERY_STARTUP { send_word(3); return true; }
    if size == G_QUERY_ADAPTER || size == G_QUERY_HARDWARE {
        gpu_adapter(d,output,size == G_QUERY_HARDWARE);
        return true;
    }
    if size == G_QUERY_FEATURES {
        let hdr = d.screen.space != 0;
        send_word(d.features | G_FEATURE_OPEN_IMAGE | G_FEATURE_RECIPES | G_FEATURE_PREPARE | G_FEATURE_OVERLAP | (if hdr { G_FEATURE_HDR } else { 0 }));
        send_word(d.storage_budget);
        if hdr {
            send_word(d.screen.space);
            send_word(binary::bits_of_f32(d.screen.headroom));
            send_word(binary::bits_of_f32(d.screen.white));
        }
        return true;
    }
    if (size & G_TRIAL) != 0 {
        send_word(if gpu_trial(d,input,output,size) { 1 } else { 0 });
        return true;
    }
    if (size & G_PREVIEW) != 0 {
        if gpu_trial(d,input,output,size & ~G_PREVIEW) && output.len > 0 {
            send_word(output.len as u32);
            write_stdout(output);
            flush_stdout();
        } else { send_word(0); }
        return true;
    }
    if !gpu_receive(d,input,output,size) {
        write_stderr("WebGPU command failed\n");
        send_word(0);
        return false;
    }
    if output.len == 0 { send_word(1); }
    else { send_word(output.len as u32); write_stdout(output); }
    gpu_write_metrics(d);
    flush_stdout();
    return true;
}

// The same payload follows an offscreen reply or a window submission.
// An untimed device-local frame has no reply.
fn gpu_write_metrics(d: const GpuDevice&) {
    if d.marks > 0 {
        write_stdout(bytes_of(d.times[..]));
        send_word(if d.fresh { 1 } else { 0 });
    }
    if d.encoding != 0 { write_stdout(bytes_of(d.submission[..])); }
}
