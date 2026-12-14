// A small WebGPU command consumer for Linux. Only Goose's native FFI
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
    fn dlopen(name: const u8&, mode: i32) -> u64;
    fn dlsym(lib: u64, name: const u8&) -> u64;
    fn dlclose(lib: u64) -> i32;
}
extern "libpen-gpu-callbacks.so" {
    fn gpu_init_callbacks(argc: i32, argv: u64) = "goose_init";
    fn gpu_exit_callbacks() = "goose_exit";
}
extern "libwgpu_native.so" {
    fn wgpuCreateInstance(desc: u64) -> u64;
    fn wgpuInstanceRequestAdapter(ins: u64, opts: const WGPURequestAdapterOptions&, cb: WGPURequestAdapterCallbackInfo) -> WGPUFuture;
    fn wgpuAdapterHasFeature(adapter: u64, feature: u32) -> u32;
    fn wgpuAdapterGetInfo(adapter: u64, info: WGPUAdapterInfo&) -> u32;
    fn wgpuAdapterInfoFreeMembers(info: WGPUAdapterInfo);
    fn wgpuAdapterGetLimits(adapter: u64, limits: WGPULimits&) -> u32;
    fn wgpuAdapterRequestDevice(adapter: u64, desc: const WGPUDeviceDescriptor&, cb: WGPURequestDeviceCallbackInfo) -> WGPUFuture;
    fn wgpuDeviceGetQueue(device: u64) -> u64;
    fn wgpuQueueGetTimestampPeriod(queue: u64) -> f32;
    fn wgpuDeviceCreateQuerySet(device: u64, desc: const WGPUQuerySetDescriptor&) -> u64;
    fn wgpuQuerySetRelease(queries: u64);
    fn wgpuCommandEncoderWriteTimestamp(enc: u64, queries: u64, index: u32);
    fn wgpuCommandEncoderResolveQuerySet(enc: u64, queries: u64, first: u32, count: u32, dest: u64, offset: u64);
    fn wgpuCommandEncoderCopyBufferToBuffer(enc: u64, src: u64, start: u64, dst: u64, offset: u64, size: u64);
    fn wgpuQueueRelease(queue: u64);
    fn wgpuDeviceRelease(device: u64);
    fn wgpuAdapterRelease(adapter: u64);
    fn wgpuInstanceRelease(ins: u64);
    fn wgpuDeviceCreateBuffer(device: u64, desc: const WGPUBufferDescriptor&) -> u64;
    fn wgpuDeviceCreateTexture(device: u64, desc: const WGPUTextureDescriptor&) -> u64;
    fn wgpuTextureCreateView(texture: u64, desc: const WGPUTextureViewDescriptor&) -> u64;
    fn wgpuDeviceCreateSampler(device: u64, desc: const WGPUSamplerDescriptor&) -> u64;
    fn wgpuDeviceCreateShaderModule(device: u64, desc: const WGPUShaderModuleDescriptor&) -> u64;
    fn wgpuDeviceCreateBindGroupLayout(device: u64, desc: const WGPUBindGroupLayoutDescriptor&) -> u64;
    fn wgpuDeviceCreateBindGroup(device: u64, desc: const WGPUBindGroupDescriptor&) -> u64;
    fn wgpuDeviceCreatePipelineLayout(device: u64, desc: const WGPUPipelineLayoutDescriptor&) -> u64;
    fn wgpuDeviceCreateComputePipeline(device: u64, desc: const WGPUComputePipelineDescriptor&) -> u64;
    fn wgpuComputePipelineRelease(pipeline: u64);
    fn wgpuCommandEncoderBeginComputePass(enc: u64, desc: u64) -> u64;
    fn wgpuComputePassEncoderSetPipeline(pass: u64, pipeline: u64);
    fn wgpuComputePassEncoderSetBindGroup(pass: u64, idx: u32, group: u64, n: u64, offsets: u64);
    fn wgpuComputePassEncoderDispatchWorkgroups(pass: u64, x: u32, y: u32, z: u32);
    fn wgpuComputePassEncoderEnd(pass: u64);
    fn wgpuComputePassEncoderRelease(pass: u64);
    fn wgpuDeviceCreateRenderPipeline(device: u64, desc: const WGPURenderPipelineDescriptor&) -> u64;
    fn wgpuDeviceCreateCommandEncoder(device: u64, desc: u64) -> u64;
    fn wgpuQueueWriteBuffer(queue: u64, buffer: u64, offset: u64, data: const u8&, size: u64);
    fn wgpuQueueWriteTexture(queue: u64, dest: const WGPUTexelCopyTextureInfo&, data: const u8&, size: u64,
                            layout: const WGPUTexelCopyBufferLayout&, extent: const WGPUExtent3D&);
    fn wgpuCommandEncoderBeginRenderPass(enc: u64, desc: const WGPURenderPassDescriptor&) -> u64;
    fn wgpuCommandEncoderCopyTextureToBuffer(enc: u64, src: const WGPUTexelCopyTextureInfo&, dest: const WGPUTexelCopyBufferInfo&, size: const WGPUExtent3D&);
    fn wgpuCommandEncoderCopyTextureToTexture(enc: u64, src: const WGPUTexelCopyTextureInfo&, dest: const WGPUTexelCopyTextureInfo&, size: const WGPUExtent3D&);
    fn wgpuRenderPassEncoderSetBlendConstant(pass: u64, color: const WGPUColor&);
    fn wgpuRenderPassEncoderSetStencilReference(pass: u64, reference: u32);
    fn wgpuRenderPassEncoderSetPipeline(pass: u64, pipeline: u64);
    fn wgpuRenderPassEncoderSetBindGroup(pass: u64, idx: u32, group: u64, n: u64, offsets: u64);
    fn wgpuRenderPassEncoderSetVertexBuffer(pass: u64, idx: u32, buffer: u64, offset: u64, size: u64);
    fn wgpuRenderPassEncoderSetIndexBuffer(pass: u64, buffer: u64, fmt: u32, offset: u64, size: u64);
    fn wgpuRenderPassEncoderSetViewport(pass: u64, x: f32, y: f32, width: f32, height: f32, low: f32, high: f32);
    fn wgpuRenderPassEncoderSetScissorRect(pass: u64, x: u32, y: u32, width: u32, height: u32);
    fn wgpuRenderPassEncoderDraw(pass: u64, vertices: u32, instances: u32, first: u32, firstInstance: u32);
    fn wgpuCommandEncoderClearBuffer(enc: u64, buffer: u64, offset: u64, size: u64);
    fn wgpuRenderPassEncoderDrawIndexedIndirect(pass: u64, buffer: u64, offset: u64);
    fn wgpuRenderPassEncoderDrawIndexed(pass: u64, indices: u32, instances: u32, first: u32, baseVertex: i32, firstInstance: u32);
    fn wgpuRenderPassEncoderEnd(pass: u64);
    fn wgpuCommandEncoderFinish(enc: u64, desc: u64) -> u64;
    fn wgpuQueueSubmit(queue: u64, count: u64, commands: const u64&);
    fn wgpuBufferMapAsync(buffer: u64, mode: u64, offset: u64, size: u64, cb: WGPUBufferMapCallbackInfo) -> WGPUFuture;
    fn wgpuDevicePoll(device: u64, wait: u32, index: u64) -> u32;
    fn wgpuBufferGetConstMappedRange(buffer: u64, offset: u64, size: u64) -> u64;
    fn wgpuBufferUnmap(buffer: u64);
    fn wgpuBufferRelease(buffer: u64);
    fn wgpuTextureViewRelease(view: u64);
    fn wgpuTextureRelease(texture: u64);
    fn wgpuSamplerRelease(sampler: u64);
    fn wgpuShaderModuleRelease(shader: u64);
    fn wgpuBindGroupLayoutRelease(layout: u64);
    fn wgpuBindGroupRelease(group: u64);
    fn wgpuPipelineLayoutRelease(layout: u64);
    fn wgpuRenderPipelineRelease(pipeline: u64);
    fn wgpuRenderPassEncoderRelease(pass: u64);
    fn wgpuCommandEncoderRelease(enc: u64);
    fn wgpuCommandBufferRelease(command: u64);
    fn wgpuDeviceCreateRenderBundleEncoder(device: u64, desc: const WGPURenderBundleEncoderDescriptor&) -> u64;
    fn wgpuRenderBundleEncoderSetPipeline(encoder: u64, pipeline: u64);
    fn wgpuRenderBundleEncoderSetBindGroup(encoder: u64, slot: u32, group: u64, count: u64, offsets: u64);
    fn wgpuRenderBundleEncoderSetVertexBuffer(encoder: u64, slot: u32, buffer: u64, offset: u64, size: u64);
    fn wgpuRenderBundleEncoderSetIndexBuffer(encoder: u64, buffer: u64, format: u32, offset: u64, size: u64);
    fn wgpuRenderBundleEncoderDrawIndexed(encoder: u64, count: u32, instances: u32, first: u32, base: i32, start: u32);
    fn wgpuRenderBundleEncoderDrawIndexedIndirect(encoder: u64, buffer: u64, offset: u64);
    fn wgpuRenderBundleEncoderFinish(encoder: u64, desc: u64) -> u64;
    fn wgpuRenderBundleEncoderRelease(encoder: u64);
    fn wgpuRenderBundleRelease(bundle: u64);
    fn wgpuRenderPassEncoderExecuteBundles(pass: u64, count: u64, bundles: const u64&);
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
    kind: u32 = 0,
    handle: u64 = 0,
    view: u64 = 0,
}

root struct GpuDevice {
    callbacks: u64 = 0,
    on_map: u64 = 0,
    period: f32 = 0.0,
    queries: u64 = 0,
    resolved: u64 = 0,
    marks: i64 = 0,
    sections: u32[8] = [0;8],
    times: f32[6] = [0.0;6],
    encoding: i64 = 0,
    submission: f32[5] = [0.0;5],
    // One bit per (shadow view, joint buffer) pair.
    shadows: DepthBundle[64] = [DepthBundle {};64],
    shadow_keys: u8[>..] = [],
    instance: u64 = 0,
    adapter: u64 = 0,
    texture_families: u32 = 0,
    device: u64 = 0,
    queue: u64 = 0,
    error: u64 = 0,
    encoder: u64 = 0,
    pass: u64 = 0,
    readback: u64 = 0,
    capacity: u64 = 0,
    objects: DeviceResource[>..] = [],
}

fn gpu_device_open(d: GpuDevice&, startup: bool) -> bool {
    gpu_init_callbacks(0,0);
    d.callbacks = dlopen("libpen-gpu-callbacks.so\0"[0],2);
    if d.callbacks == 0 { return false; }
    d.on_map = dlsym(d.callbacks,"pen_gpu_map\0"[0]);
    let request = dlsym(d.callbacks,"pen_gpu_request\0"[0]);
    let error = dlsym(d.callbacks,"pen_gpu_error\0"[0]);
    if request == 0 || error == 0 || d.on_map == 0 { return false; }
    d.instance = wgpuCreateInstance(0);
    if d.instance == 0 { return false; }

    var result: u64[2] = [0;2];
    var software: u8[>..] = [];
    let fallback = env("PEN_SOFTWARE",software) && software[..] == "1";
    let opts = WGPURequestAdapterOptions {
        forceFallbackAdapter: if fallback { 1 } else { 0 },
        powerPreference: WGPUPowerPreference_HighPerformance,
        backendType: WGPUBackendType_Vulkan,
    };
    let cb = WGPURequestAdapterCallbackInfo {
        mode: WGPUCallbackMode_AllowSpontaneous, callback: request, userdata1: gpu_address(result[0]),
    };
    let _ = wgpuInstanceRequestAdapter(d.instance,opts,cb);
    if result[0] != WGPURequestAdapterStatus_Success || result[1] == 0 { return false; }
    d.adapter = result[1];
    if startup { send_word(1); }

    var limits = WGPULimits {};
    if wgpuAdapterGetLimits(d.adapter,limits) != WGPUStatus_Success { return false; }
    let compression: u32[3] = [WGPUFeatureName_TextureCompressionBC,WGPUFeatureName_TextureCompressionASTC,
                               WGPUFeatureName_TextureCompressionETC2];
    var required: u32[5] = [0; 5];
    var count: i64 = 0;
    for feature,i in compression {
        if wgpuAdapterHasFeature(d.adapter,feature) != 0 {
            d.texture_families |= KTX_FAMILIES[i];
            required[count] = feature;
            count += 1;
        }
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
    if startup { send_word(2); }
    d.queue = wgpuDeviceGetQueue(d.device);
    if timestamps && d.queue != 0 { d.period = wgpuQueueGetTimestampPeriod(d.queue); }
    d.objects.push(DeviceResource {});
    return d.queue != 0;
}

fn release_resource(r: DeviceResource) {
    if r.view != 0 { wgpuTextureViewRelease(r.view); }
    if r.handle == 0 { return; }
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
    if d.pass != 0 { wgpuRenderPassEncoderRelease(d.pass); }
    if d.encoder != 0 { wgpuCommandEncoderRelease(d.encoder); }
    for view in d.shadows { if view.bundle != 0 { wgpuRenderBundleRelease(view.bundle); } }
    for obj in d.objects { release_resource(obj); }
    if d.readback != 0 { wgpuBufferRelease(d.readback); }
    if d.queries != 0 { wgpuQuerySetRelease(d.queries); }
    if d.resolved != 0 { wgpuBufferRelease(d.resolved); }
    if d.queue != 0 { wgpuQueueRelease(d.queue); }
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
    desc.format = next_word(r);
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
    desc.maxAnisotropy = next_word(r) as! u16;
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

fn gpu_make_pipeline(d: const GpuDevice&, r: GpuReader&) -> u64 {
    var desc = WGPURenderPipelineDescriptor {};
    desc.vertex.module_ = gpu_handle(d,next_word(r),G_SHADER);
    desc.vertex.entryPoint = next_string(r);
    var fragment = WGPUFragmentState {};
    let fs = next_word(r);
    if fs != 0 {
        fragment.module_ = gpu_handle(d,fs,G_SHADER);
        fragment.entryPoint = next_string(r);
    }
    desc.layout = gpu_make_pipeline_layout(d,r);
    let buffers = next_count(r,16);
    var streams: WGPUVertexBufferLayout[16] = [WGPUVertexBufferLayout {};16];
    var attributes: WGPUVertexAttribute[64] = [WGPUVertexAttribute {};64];
    var num: i64 = 0;
    for i in buffers {
        streams[i].stepMode = next_word(r);
        streams[i].arrayStride = next_word(r) as u64;
        let n = next_count(r,64-num);
        streams[i].attributeCount = n as u64;
        if n > 0 { streams[i].attributes = gpu_address(attributes[num]); }
        for _ in n {
            attributes[num].format = next_word(r);
            attributes[num].offset = next_word(r) as u64;
            attributes[num].shaderLocation = next_word(r);
            num += 1;
        }
    }
    desc.vertex.bufferCount = buffers as u64;
    if buffers != 0 { desc.vertex.buffers = gpu_address(streams[0]); }
    desc.primitive.topology = next_word(r);
    desc.primitive.cullMode = next_word(r);
    desc.primitive.frontFace = next_word(r);
    desc.multisample.count = next_word(r);
    desc.multisample.mask = 0xffffffff;
    var depth = WGPUDepthStencilState { stencilReadMask: 0xffffffff, stencilWriteMask: 0xffffffff };
    depth.format = next_word(r);
    if depth.format != 0 {
        let comparison = next_word(r);
        depth.depthCompare = comparison&255;
        let mask = comparison>>G_STENCIL_SHIFT;
        depth.depthWriteEnabled = next_word(r);
        depth.depthBias = next_word(r) as! i32;
        depth.depthBiasSlopeScale = next_float(r);
        depth.depthBiasClamp = next_float(r);
        if depth.format == G_DEPTH_STENCIL {
            depth.stencilFront = WGPUStencilFaceState {
                compare: WGPUCompareFunction_Always,
                failOp: WGPUStencilOperation_Keep, depthFailOp: WGPUStencilOperation_Keep,
                passOp: if depth.depthWriteEnabled == 1 { WGPUStencilOperation_Replace } else { WGPUStencilOperation_Keep } };
            if mask != 0 {
                depth.stencilReadMask = mask;
                depth.stencilWriteMask = 0;
                depth.stencilFront.compare = WGPUCompareFunction_Equal;
                depth.stencilFront.passOp = WGPUStencilOperation_Keep;
            }
            depth.stencilBack = depth.stencilFront;
        }
        desc.depthStencil = gpu_address(depth);
    }
    let colors = next_count(r,8);
    var targets: WGPUColorTargetState[8] = [WGPUColorTargetState {};8];
    var blends: WGPUBlendState[8] = [WGPUBlendState {};8];
    for i in colors {
        targets[i].format = next_word(r);
        let mode = next_word(r);
        if mode != G_REPLACE {
            blends[i] = gpu_blend_state(mode);
            targets[i].blend = gpu_address(blends[i]);
        }
        targets[i].writeMask = next_word(r) as u64;
    }
    if fs != 0 {
        fragment.targetCount = colors as u64;
        if colors != 0 { fragment.targets = gpu_address(targets[0]); }
        desc.fragment = gpu_address(fragment);
    }
    let pipeline = wgpuDeviceCreateRenderPipeline(d.device,desc);
    wgpuPipelineLayoutRelease(desc.layout);
    return pipeline;
}

fn gpu_make_compute(d: const GpuDevice&, r: GpuReader&) -> u64 {
    var desc = WGPUComputePipelineDescriptor {};
    desc.compute.module_ = gpu_handle(d,next_word(r),G_SHADER);
    desc.compute.entryPoint = next_string(r);
    desc.layout = gpu_make_pipeline_layout(d,r);
    let id = wgpuDeviceCreateComputePipeline(d.device,desc);
    wgpuPipelineLayoutRelease(desc.layout);
    return id;
}

fn gpu_dispatch(d: const GpuDevice&, r: GpuReader&) -> bool {
    if d.pass != 0 { return false; }
    let pipeline = gpu_handle(d,next_word(r),G_COMPUTE);
    let pass = wgpuCommandEncoderBeginComputePass(d.encoder,0);
    if pass == 0 { return false; }
    wgpuComputePassEncoderSetPipeline(pass,pipeline);
    let count = next_count(r,16);
    for i in count {
        let group = gpu_handle(d,next_word(r),G_GROUP);
        wgpuComputePassEncoderSetBindGroup(pass,i as u32,group,0,0);
    }
    let x = next_word(r);
    let y = next_word(r);
    let z = next_word(r);
    wgpuComputePassEncoderDispatchWorkgroups(pass,x,y,z);
    wgpuComputePassEncoderEnd(pass);
    wgpuComputePassEncoderRelease(pass);
    return true;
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
    else if op == G_COMPUTE { obj.handle = gpu_make_compute(d,r); }
    else if op == G_PIPELINE { obj.handle = gpu_make_pipeline(d,r); }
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
            wgpuRenderBundleEncoderSetPipeline(encoder,shadow_object(d,next_word(r),G_PIPELINE,bit));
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
        wgpuRenderPassEncoderSetPipeline(d.pass,gpu_handle(d,next_word(r),G_PIPELINE));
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
    if d.pass != 0 || d.marks >= d.sections.len || section > G_TOTAL_MS ||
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

// The timestamps follow the last padded row in the same readback. The
// fallback measures queue completion before the CPU copies any pixels.
fn gpu_times(d: GpuDevice&, address: u64, elapsed: i64) {
    for i in d.times.len { d.times[i] = -1.0; }
    d.times[5] = (elapsed/1000000.0) as f32;
    if d.period <= 0.0 || d.marks < 2 { return; }
    var ticks: u8[64] = [0;64];
    let _ = copy_pixels(ticks[0],address,(d.marks*8) as u64);
    var values: f32[6] = [0.0;6];
    var last = binary::u64le(ticks,0);
    for i in 1..d.marks {
        let tick = binary::u64le(ticks,i*8);
        if tick < last { return; }
        let ms = ((tick-last) as f32)*d.period*0.000001;
        values[d.sections[i]] += ms;
        values[5] += ms;
        last = tick;
    }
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
        d.submission[2] = ((clock_ns()-finished)/1000000.0) as f32;
    }
    wgpuCommandBufferRelease(command);
    return d.error == 0;
}

// A headless frame can return only the timestamps, with no pixel copy.
fn gpu_read_picture<Read>(d: GpuDevice&, r: GpuReader&, op: u32) -> bool {
    var id: u64 = 0;
    var width: u32 = 0;
    var height: u32 = 0;
    if op != G_SUBMIT {
        id = gpu_handle(d,next_word(r),G_TEXTURE);
        width = next_word(r);
        height = next_word(r);
        if width == 0 || height == 0 || width > 16384 || height > 16384 { return false; }
    }
    let bytes: u32 = if op == G_READ_RGBA32F { 16 } else { 4 };
    let stride = (width*bytes + 255) & 0xffffff00;
    let end = (stride as u64)*(height as u64);
    let extra: u64 = if d.period > 0.0 { (d.marks*8) as u64 } else { 0 };
    let length = end + extra;
    if length == 0 {
        let start = clock_ns();
        if !gpu_submit(d) { return false; }
        let _ = wgpuDevicePoll(d.device,1,0);
        gpu_times(d,0,clock_ns()-start);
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
    if ok && d.marks > 0 { gpu_times(d,address+end,clock_ns()-submitted); }
    // Consume the mapped rows synchronously. Nothing can refer to
    // this address after the buffer is unmapped, including on failure.
    let consumed = ok && (op == G_SUBMIT || Read(address,width,height,bytes,stride));
    wgpuBufferUnmap(d.readback);
    return consumed;
}

fn gpu_execute<Read>(d: GpuDevice&, input: const u8[:], finish: bool) -> bool {
    var r = GpuReader { bytes: input };
    if d.encoder == 0 {
        d.encoding = 0;
        d.marks = 0;
        d.encoder = wgpuDeviceCreateCommandEncoder(d.device,0);
        if d.encoder == 0 { return false; }
    } else if d.encoding != 0 {
        // Exclude waiting for the host between upload chunks.
        d.encoding = clock_ns();
    }
    while r.pos < input.len {
        let op = next_word(r);
        if op >= G_BUFFER && op <= G_COMPUTE {
            if !gpu_create(d,r,op) { return false; }
        } else if op == G_DROP {
            gpu_resource(d,next_word(r),DeviceResource {});
        } else if op == G_UPLOAD {
            let buffer = gpu_handle(d,next_word(r),G_BUFFER);
            let offset = next_word(r);
            let data = next_blob(r);
            if data.len > 0 { wgpuQueueWriteBuffer(d.queue,buffer,offset as u64,data[0],data.len as u64); }
        } else if op == G_TEXELS {
            gpu_write_texels(d,r);
        } else if op == G_DISPATCH {
            if !gpu_dispatch(d,r) { return false; }
        } else if op == G_SHADOW_PASS {
            if !replay_shadow(d,r) { return false; }
        } else if op == G_BEGIN {
            if !gpu_begin_pass(d,r) { return false; }
        } else if op == G_CLEAR_BUFFER {
            let buffer = gpu_handle(d,next_word(r),G_BUFFER);
            let offset = next_word(r);
            wgpuCommandEncoderClearBuffer(d.encoder,buffer,offset as u64,next_word(r) as u64);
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
        } else if op == G_SUBMIT && d.marks == 0 {
            return finish && r.pos == input.len && d.pass == 0 && gpu_submit(d);
        } else if op == G_READ || op == G_READ_RGBA32F || op == G_SUBMIT {
            if !finish || d.pass != 0 || !gpu_read_picture<Read>(d,r,op) { return false; }
            return r.pos == input.len && d.error == 0;
        } else if !gpu_pass_op(d,r,op) { return false; }
        if d.error != 0 { write_stderr(str("\nGPU operation ",op," at ",r.pos," failed\n")); return false; }
    }
    if d.encoding != 0 { d.submission[0] += ((clock_ns()-d.encoding)/1000000.0) as f32; }
    return !finish;
}

// A rejected trial still consumes the rest of the message. This keeps
// the following input poll aligned even if an early shader failed.
fn gpu_receive_rows<Read>(d: GpuDevice&, input: u8[>..]&, first: u32) -> bool {
    var header = first;
    var ok = true;
    while true {
        let n = header & 0x3fffffff;
        let more = (header&G_MORE) != 0;
        if n == 0 || !read_exact(input,n as i64) { return false; }
        if ok { ok = gpu_execute<Read>(d,input,!more); }
        if !more { return ok; }
        if !read_exact(input,4) { return false; }
        header = binary::u32le(input,0);
    }
    return false;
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
            if !hardware { output.append(" (Vulkan)"); }
        }
        wgpuAdapterInfoFreeMembers(info);
    }
    send_word(output.len as u32);
    if output.len > 0 { write_stdout(output); flush_stdout(); }
}

fn gpu_exchange(d: GpuDevice&, input: u8[>..]&, output: u8[>..]&) -> bool {
    if !read_exact(input,4) { return false; }
    let size = binary::u32le(input,0);
    if d.device == 0 && !gpu_device_open(d,size == G_QUERY_STARTUP) {
        write_stderr("cannot open a Vulkan WebGPU adapter\n");
        send_word(0);
        return false;
    }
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
    if size == G_QUERY_FAMILIES { send_word(d.texture_families); return true; }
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
    if d.marks > 0 { write_stdout(bytes_of(d.times[..])); }
    if d.encoding != 0 { write_stdout(bytes_of(d.submission[..])); }
    flush_stdout();
    return true;
}
