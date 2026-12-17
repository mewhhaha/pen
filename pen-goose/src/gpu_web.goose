// WebGPU device for the browser. The same renderer supplies both this
// binding and gpu_native. Web IDL descriptors use string-valued enums.
// The host holds only temporary dictionaries and opaque device handles.
import std;
import text_util;
import gpu_reader;
import gpu_wire;
import texture_formats;

root struct WebDevice {
    trial: bool = false,
    kind: u32[>..] = [],
}

extern fn w_trial_begin() = "wgpu_trial_begin";
extern fn w_trial_end() -> bool = "wgpu_trial_end";
extern fn wgpu_open() -> bool = "wgpu_open";
extern fn wgpu_feature(name: const u8[:]) -> bool = "wgpu_feature";
extern fn w_dict() = "wgpu_dict";
extern fn w_list() = "wgpu_list";
extern fn w_field(key: const u8[:]) = "wgpu_field";
extern fn w_num(key: const u8[:], n: f64) = "wgpu_number";
extern fn w_flag(key: const u8[:], b: bool) = "wgpu_bool";
extern fn w_text(key: const u8[:], value: const u8[:]) = "wgpu_text";
extern fn w_ref(key: const u8[:], id: u32) = "wgpu_ref";
extern fn w_view_ref(key: const u8[:], id: u32) = "wgpu_view_ref";
extern fn w_buffer(id: u32) = "wgpu_buffer";
extern fn w_texture(id: u32) = "wgpu_texture";
extern fn w_sampler(id: u32) = "wgpu_sampler";
extern fn w_module(id: u32) = "wgpu_module";
extern fn w_layout(id: u32) = "wgpu_layout";
extern fn w_group(id: u32) = "wgpu_group";
extern fn w_pipeline_layout(id: u32) = "wgpu_pipeline_layout";
extern fn w_pipeline(id: u32, limit: u32) = "wgpu_pipeline";
extern fn w_compute(id: u32) = "wgpu_compute";
extern fn w_view(id: u32, parent: u32) = "wgpu_view";
extern fn w_drop(id: u32) = "wgpu_drop";
extern fn w_submit() = "wgpu_submit";
extern fn w_encoder() = "wgpu_encoder";
extern fn w_write(id: u32, offset: u32, bytes: const u8[:]) = "wgpu_write";
extern fn w_texels(id: u32, mip: u32, x: u32, y: u32, z: u32, w: u32, h: u32, stride: u32, bytes: const u8[:]) = "wgpu_texels";
extern fn w_copy_buffer(from: u32, to: u32, n: u32) = "wgpu_copy_buffer";
extern fn w_copy(from: u32, to: u32, w: u32, h: u32, x: u32, y: u32) = "wgpu_copy";
extern fn w_render_pass() = "wgpu_render_pass";
extern fn w_compute_pass() = "wgpu_compute_pass";
extern fn w_end() = "wgpu_end";
extern fn w_set_pipeline(id: u32) -> bool = "wgpu_set_pipeline";
extern fn w_set_group(index: u32, id: u32, offsets: const u32[:]) = "wgpu_set_group";
extern fn w_vertex(index: u32, id: u32, offset: u32, size: u32) = "wgpu_vertex";
extern fn w_index(id: u32, fmt: const u8[:], offset: u32, size: u32) = "wgpu_index";
extern fn w_draw(count: u32, instances: u32, first: u32, start: u32) = "wgpu_draw";
extern fn w_clear_buffer(id: u32, offset: u32, size: u32) = "wgpu_clear_buffer";
extern fn w_draw_indirect(id: u32, offset: u32) = "wgpu_draw_indirect";
extern fn w_draw_indexed(count: u32, instances: u32, first: u32, base: i32, start: u32) = "wgpu_draw_indexed";
extern fn w_viewport(x: f32, y: f32, w: f32, h: f32) = "wgpu_viewport";
extern fn w_scissor(x: u32, y: u32, w: u32, h: u32) = "wgpu_scissor";
extern fn w_blend(r: f32, g: f32, b: f32, a: f32) = "wgpu_blend";
extern fn w_stencil(n: u32) = "wgpu_stencil";
extern fn w_dispatch(x: u32, y: u32, z: u32) = "wgpu_dispatch";
extern fn w_present(id: u32, width: u32, height: u32) = "wgpu_present";
extern fn w_read(id: u32, width: u32, height: u32, out: u8[:]) -> bool = "wgpu_read";

fn web_open() -> u32 {
    let optional: const u8[:][3] = ["texture-compression-bc","texture-compression-astc","texture-compression-etc2"];
    w_list();
    for feature in optional { w_text("",feature); }
    if !wgpu_open() { abort("WebGPU is unavailable"); }
    var families: u32 = 0;
    for feature,i in optional { if wgpu_feature(feature) { families |= KTX_FAMILIES[i]; } }
    return families;
}

fn web_format(fmt: u32) -> const u8[:] {
    if fmt == G_R8 { return "r8unorm"; }
    if fmt == G_R8UINT { return "r8uint"; }
    if fmt == G_R16F { return "r16float"; }
    if fmt == G_RG8 { return "rg8unorm"; }
    if fmt == G_R32UINT { return "r32uint"; }
    if fmt == G_R32F { return "r32float"; }
    if fmt == G_RG16F { return "rg16float"; }
    if fmt == G_RGBA8 { return "rgba8unorm"; }
    if fmt == G_SRGBA8 { return "rgba8unorm-srgb"; }
    if fmt == G_RGBA16F { return "rgba16float"; }
    if fmt == G_RGBA32F { return "rgba32float"; }
    if fmt == G_STENCIL { return "stencil8"; }
    if fmt == G_DEPTH24 { return "depth24plus"; }
    if fmt == G_DEPTH_STENCIL { return "depth24plus-stencil8"; }
    if fmt == G_DEPTH { return "depth32float"; }
    if fmt == G_BC7 { return "bc7-rgba-unorm"; }
    if fmt == G_BC7+1 { return "bc7-rgba-unorm-srgb"; }
    if fmt == G_ASTC4 { return "astc-4x4-unorm"; }
    if fmt == G_ASTC4+1 { return "astc-4x4-unorm-srgb"; }
    if fmt == G_ETC2 { return "etc2-rgba8unorm"; }
    if fmt == G_ETC2+1 { return "etc2-rgba8unorm-srgb"; }
    abort("unknown texture format");
}

fn web_dimension(dim: u32) -> const u8[:] {
    if dim == G_D2 { return "2d"; }
    if dim == G_ARRAY { return "2d-array"; }
    if dim == G_CUBE { return "cube"; }
    if dim == G_CUBES { return "cube-array"; }
    if dim == G_D3 { return "3d"; }
    abort("unknown texture dimension");
}

fn web_compare(mode: u32) -> const u8[:] {
    if mode == G_LESS { return "less"; }
    if mode == G_LEQUAL { return "less-equal"; }
    if mode == G_GREATER { return "greater"; }
    if mode == G_GEQUAL { return "greater-equal"; }
    if mode == 1 { return "never"; }
    if mode == 3 { return "equal"; }
    if mode == 6 { return "not-equal"; }
    return "always";
}

fn web_texture(id: u32, r: GpuReader&) {
    w_list();
    for _ in 3 { w_num("",next_word(r)); }
    w_field("size");
    w_num("mipLevelCount",next_word(r));
    w_num("sampleCount",next_word(r));
    let format = next_word(r);
    if (format&G_SRGB_VIEW) != 0 {
        w_list();
        w_text("",web_format(g_srgb_format(format)));
        w_field("viewFormats");
    }
    w_text("format",web_format(format & ~G_SRGB_VIEW));
    w_num("usage",next_word(r));
    let dim = next_word(r);
    w_text("dimension",if dim == G_D3 { "3d" } else { "2d" });
    w_texture(id);
    w_dict();
    w_text("dimension",web_dimension(dim));
    w_view(id,id);
}

fn web_view(id: u32, r: GpuReader&) {
    let parent = next_word(r);
    w_text("format",web_format(next_word(r)));
    w_text("dimension",web_dimension(next_word(r)));
    let aspect = next_word(r);
    if aspect == 2 { w_text("aspect","stencil-only"); }
    if aspect == 3 { w_text("aspect","depth-only"); }
    w_num("baseMipLevel",next_word(r));
    w_num("mipLevelCount",next_word(r));
    w_num("baseArrayLayer",next_word(r));
    w_num("arrayLayerCount",next_word(r));
    w_view(id,parent);
}

fn web_sampler(id: u32, r: GpuReader&) {
    let mode = next_word(r);
    let address = if mode == 2 { "repeat" } else if mode == 3 { "mirror-repeat" } else { "clamp-to-edge" };
    w_text("addressModeU",address);
    w_text("addressModeV",address);
    w_text("addressModeW",address);
    let filter = if next_word(r) == 2 { "linear" } else { "nearest" };
    w_text("minFilter",filter);
    w_text("magFilter",filter);
    w_text("mipmapFilter",if next_word(r) == 2 { "linear" } else { "nearest" });
    let compare = next_word(r);
    if compare != 0 { w_text("compare",web_compare(compare)); }
    let quality = next_word(r);
    if quality == 0 { w_num("lodMaxClamp",0); }
    else { w_num("maxAnisotropy",quality); }
    w_sampler(id);
}

fn web_layout(id: u32, r: GpuReader&) {
    w_list();
    for _ in next_count(r,256) {
        w_dict();
        w_num("binding",next_word(r));
        w_num("visibility",next_word(r));
        let kind = next_word(r);
        let dim = next_word(r);
        let opts = next_word(r);
        w_dict();
        if kind == G_BIND_UNIFORM || kind == G_BIND_STORAGE || kind == G_BIND_MUTABLE {
            if kind == G_BIND_STORAGE { w_text("type","read-only-storage"); }
            if kind == G_BIND_MUTABLE { w_text("type","storage"); }
            w_flag("hasDynamicOffset",opts != 0);
            w_field("buffer");
        } else if kind == G_BIND_SAMPLER || kind == G_BIND_COMPARE || kind == G_BIND_NEAREST {
            if kind == G_BIND_COMPARE { w_text("type","comparison"); }
            if kind == G_BIND_NEAREST { w_text("type","non-filtering"); }
            w_field("sampler");
        } else if kind == G_BIND_WRITE {
            w_text("format",web_format(opts));
            w_text("viewDimension",web_dimension(dim));
            w_field("storageTexture");
        } else {
            if kind == G_BIND_DEPTH { w_text("sampleType","depth"); }
            if kind == G_BIND_FLOAT { w_text("sampleType","unfilterable-float"); }
            if kind == G_BIND_UINT { w_text("sampleType","uint"); }
            w_text("viewDimension",web_dimension(dim));
            w_flag("multisampled",opts != 0);
            w_field("texture");
        }
        w_field("");
    }
    w_field("entries");
    w_layout(id);
}

fn web_group(d: const WebDevice&, id: u32, r: GpuReader&) {
    w_ref("layout",next_word(r));
    w_list();
    for _ in next_count(r,256) {
        w_dict();
        w_num("binding",next_word(r));
        let res = next_word(r);
        let offset = next_word(r);
        let size = next_word(r);
        let kind = d.kind[res];
        if kind == G_BUFFER {
            w_dict();
            w_ref("buffer",res);
            w_num("offset",offset);
            if size > 0 { w_num("size",size); }
            w_field("resource");
        } else if kind == G_SAMPLER { w_ref("resource",res); }
        else { w_view_ref("resource",res); }
        w_field("");
    }
    w_field("entries");
    w_group(id);
}

// Register zero is reserved for the temporary pipeline layout. The
// WebGPU pipeline retains it when the register is reused.
fn web_pipeline_layout(r: GpuReader&) {
    w_dict();
    w_list();
    for _ in next_count(r,16) { w_ref("",next_word(r)); }
    w_field("bindGroupLayouts");
    w_pipeline_layout(0);
}

fn web_attribute(kind: u32) -> const u8[:] {
    if kind == G_UINT16X4 { return "uint16x4"; }
    if kind == G_FLOAT { return "float32"; }
    if kind == G_FLOAT2 { return "float32x2"; }
    if kind == G_FLOAT3 { return "float32x3"; }
    if kind == G_FLOAT4 { return "float32x4"; }
    abort("unknown vertex format");
}

fn web_buffers(r: GpuReader&) {
    w_list();
    for _ in next_count(r,16) {
        w_dict();
        if next_word(r) == 2 { w_text("stepMode","instance"); }
        w_num("arrayStride",next_word(r));
        w_list();
        for _ in next_count(r,64) {
            w_dict();
            w_text("format",web_attribute(next_word(r)));
            w_num("offset",next_word(r));
            w_num("shaderLocation",next_word(r));
            w_field("");
        }
        w_field("attributes");
        w_field("");
    }
    w_field("buffers");
}

fn web_factors(key: const u8[:], src: const u8[:], dst: const u8[:]) {
    w_dict();
    w_text("operation","add");
    w_text("srcFactor",src);
    w_text("dstFactor",dst);
    w_field(key);
}

fn web_blend(mode: u32) {
    w_dict();
    let dst = if mode == G_ADD { "one" } else { "one-minus-src-alpha" };
    if mode == G_REVEAL {
        web_factors("color","zero","one-minus-src");
        web_factors("alpha","zero","one-minus-src");
        w_field("blend");
        return;
    }
    if mode == G_CONSTANT { web_factors("color","constant","one-minus-constant"); }
    else if mode == G_MULTIPLY { web_factors("color","dst","zero"); }
    else if mode == G_OPAQUE { web_factors("color","one","zero"); }
    else if mode == G_ALPHA || mode == G_TRANSLUCENT { web_factors("color","src-alpha",dst); }
    else { web_factors("color","one",dst); }
    if mode == G_OPAQUE { web_factors("alpha","zero","zero"); }
    else if mode == G_TRANSLUCENT || mode == G_CONSTANT { web_factors("alpha","zero","one"); }
    else { web_factors("alpha","one",dst); }
    w_field("blend");
}

fn web_pipeline(id: u32, r: GpuReader&, compute: bool) {
    w_dict();
    w_ref("module",next_word(r));
    w_text("entryPoint",next_blob(r));
    if compute {
        w_field("compute");
        web_pipeline_layout(r);
        w_ref("layout",0);
        w_compute(id);
        return;
    }
    let fragment = next_word(r);
    let entry = if fragment == 0 { "" } else { next_blob(r) };
    web_pipeline_layout(r);
    web_buffers(r);
    w_field("vertex");
    w_ref("layout",0);
    w_dict();
    let prim = next_word(r);
    if prim == 1 { w_text("topology","point-list"); }
    if prim == 2 { w_text("topology","line-list"); }
    if prim == 3 { w_text("topology","line-strip"); }
    if prim == 5 { w_text("topology","triangle-strip"); }
    let cull = next_word(r);
    if cull == G_CULL_BACK { w_text("cullMode","back"); }
    if cull == G_CULL_FRONT { w_text("cullMode","front"); }
    if next_word(r) == 2 { w_text("frontFace","cw"); }
    w_field("primitive");
    w_dict();
    w_num("count",next_word(r));
    w_field("multisample");
    let depth = next_word(r);
    if depth != 0 {
        w_dict();
        w_text("format",web_format(depth));
        let comparison = next_word(r);
        let mask = comparison>>G_STENCIL_SHIFT;
        w_text("depthCompare",web_compare(comparison&255));
        let writes = next_word(r) == 1;
        w_flag("depthWriteEnabled",writes);
        w_num("depthBias",next_word(r) as! i32);
        w_num("depthBiasSlopeScale",next_float(r));
        w_num("depthBiasClamp",next_float(r));
        if depth == G_DEPTH_STENCIL && mask != 0 {
            w_num("stencilReadMask",mask);
            w_num("stencilWriteMask",0);
            w_dict(); w_text("compare","equal"); w_field("stencilFront");
            w_dict(); w_text("compare","equal"); w_field("stencilBack");
        } else if depth == G_DEPTH_STENCIL && writes {
            w_dict(); w_text("passOp","replace"); w_field("stencilFront");
            w_dict(); w_text("passOp","replace"); w_field("stencilBack");
        }
        w_field("depthStencil");
    }
    let colors = next_count(r,8);
    if fragment != 0 {
        w_dict();
        w_ref("module",fragment);
        w_text("entryPoint",entry);
        w_list();
        for _ in colors {
            w_dict();
            w_text("format",web_format(next_word(r)));
            let mode = next_word(r);
            if mode != G_REPLACE { web_blend(mode); }
            w_num("writeMask",next_word(r));
            w_field("");
        }
        w_field("targets");
        w_field("fragment");
    } else if colors != 0 { abort("missing fragment shader"); }
    // Keep at most three render pipelines compiling. A pending
    // pipeline suspends its first use, leaving unrelated draws free.
    w_pipeline(id,3);
}

fn web_resource(d: WebDevice&, r: GpuReader&, op: u32) {
    let id = next_word(r);
    if id >= d.kind.len { d.kind.resize((id as i64)+1,0); }
    d.kind[id] = op;
    w_dict();
    if op == G_BUFFER {
        w_num("size",next_word(r));
        w_num("usage",next_word(r)|8);
        w_buffer(id);
    } else if op == G_TEXTURE { web_texture(id,r); }
    else if op == G_VIEW { web_view(id,r); }
    else if op == G_SAMPLER { web_sampler(id,r); }
    else if op == G_SHADER {
        let code = next_blob(r);
        // Desktop WGSL accepts derivatives behind per-instance branches.
        // Keep browser diagnostics for these shaders and respect explicit
        // directives from the author.
        if find(code,"@fragment") >= 0 && find(code,"derivative_uniformity") < 0 {
            w_text("code",str("diagnostic(warning, derivative_uniformity);\n",code));
        } else { w_text("code",code); }
        w_module(id);
    }
    else if op == G_LAYOUT { web_layout(id,r); }
    else if op == G_GROUP { web_group(d,id,r); }
    else { web_pipeline(id,r,op == G_COMPUTE); }
}

fn web_load(mode: u32) -> const u8[:] {
    return if mode == 2 { "clear" } else { "load" };
}

fn web_pass(r: GpuReader&) {
    w_dict();
    w_list();
    for _ in next_count(r,8) {
        w_dict();
        w_view_ref("view",next_word(r));
        let target = next_word(r);
        if target != 0 { w_view_ref("resolveTarget",target); }
        w_text("loadOp",web_load(next_word(r)));
        w_text("storeOp","store");
        w_list();
        for _ in 4 { w_num("",next_float(r)); }
        w_field("clearValue");
        w_field("");
    }
    w_field("colorAttachments");
    let depth = next_word(r);
    if depth != 0 {
        w_dict();
        w_view_ref("view",depth);
        let load = next_word(r);
        let clear = next_float(r);
        if load == G_READ_ONLY { w_flag("depthReadOnly",true); }
        else {
            w_text("depthLoadOp",web_load(load));
            w_text("depthStoreOp","store");
            w_num("depthClearValue",clear);
        }
        let stencil = next_word(r);
        if stencil == G_READ_ONLY { w_flag("stencilReadOnly",true); }
        else if stencil != 0 {
            w_text("stencilLoadOp",web_load(stencil));
            w_text("stencilStoreOp","store");
        }
        w_field("depthStencilAttachment");
    }
    w_render_pass();
}

fn web_execute(d: WebDevice&, bytes: const u8[:], pixels: u8[>..]&, finish: bool, present: bool = false) -> bool {
    var r = GpuReader { bytes: bytes };
    var offsets: u32[16] = [0;16];
    while r.pos < bytes.len {
        let op = next_word(r);
        if op >= G_BUFFER && op <= G_COMPUTE {
            web_resource(d,r,op);
        } else if op == G_DROP {
            let id = next_word(r);
            w_drop(id);
            if id < d.kind.len { d.kind[id] = 0; }
        } else if op == G_UPLOAD {
            let id = next_word(r);
            let offset = next_word(r);
            let data = next_blob(r);
            if data.len > 0 { w_write(id,offset,data); }
        } else if op == G_TEXELS {
            let id = next_word(r);
            let mip = next_word(r);
            let z = next_word(r);
            let x = next_word(r);
            let y = next_word(r);
            let w = next_word(r);
            let h = next_word(r);
            let stride = next_word(r);
            let data = next_blob(r);
            if data.len > 0 { w_texels(id,mip,x,y,z,w,h,stride,data); }
        } else if op == G_COPY_BUFFER {
            w_copy_buffer(next_word(r),next_word(r),next_word(r));
        } else if op == G_COPY {
            w_copy(next_word(r),next_word(r),next_word(r),next_word(r),next_word(r),next_word(r));
        } else if op == G_DISPATCH || op == G_DISPATCH_BATCH {
            w_compute_pass();
            if !w_set_pipeline(next_word(r)) { return false; }
            if op == G_DISPATCH_BATCH {
                for _ in next_count(r,(r.bytes.len-r.pos)/8) {
                    w_set_group(0,next_word(r),offsets[..0]);
                    w_dispatch(next_word(r),1,1);
                }
            } else {
                for i in next_count(r,16) { w_set_group(i as u32,next_word(r),offsets[..0]); }
                w_dispatch(next_word(r),next_word(r),next_word(r));
            }
            w_end();
        } else if op == G_BEGIN { web_pass(r); }
        else if op == G_END { w_end(); }
        else if op == G_SET_PIPELINE { if !w_set_pipeline(next_word(r)) { return false; } }
        else if op == G_SET_GROUP {
            let index = next_word(r);
            let id = next_word(r);
            let n = next_count(r,16);
            for i in n { offsets[i] = next_word(r); }
            w_set_group(index,id,offsets[..n]);
        } else if op == G_BLEND_COLOR {
            w_blend(next_float(r),next_float(r),next_float(r),next_float(r));
        } else if op == G_STENCIL_REFERENCE { w_stencil(next_word(r)); }
        else if op == G_VERTEX || op == G_INDEX {
            let index = next_word(r);
            let id = next_word(r);
            let offset = next_word(r);
            let size = next_word(r);
            if op == G_VERTEX { w_vertex(index,id,offset,size); }
            else { w_index(id,if index == 1 { "uint16" } else { "uint32" },offset,size); }
        } else if op == G_CLEAR_BUFFER {
            w_clear_buffer(next_word(r),next_word(r),next_word(r));
        } else if op == G_DRAW_INDEXED_INDIRECT {
            w_draw_indirect(next_word(r),next_word(r));
        } else if op == G_DRAW || op == G_DRAW_INDEXED {
            let count = next_word(r);
            let instances = next_word(r);
            let first = next_word(r);
            let start = next_word(r);
            if op == G_DRAW { w_draw(count,instances,first,start); }
            else { w_draw_indexed(count,instances,first,next_word(r) as! i32,start); }
        } else if op == G_VIEWPORT {
            w_viewport(next_float(r),next_float(r),next_float(r),next_float(r));
        } else if op == G_SCISSOR {
            w_scissor(next_word(r),next_word(r),next_word(r),next_word(r));
        } else if op == G_CAMERA_END {
            w_submit();
            w_encoder();
        } else if op == G_SUBMIT {
            if !finish || r.pos != bytes.len { return false; }
            w_submit();
            return true;
        } else if op == G_READ {
            let id = next_word(r);
            let width = next_word(r);
            let height = next_word(r);
            if !finish || r.pos != bytes.len { return false; }
            if d.trial { return true; }
            if !present {
                // Direct presentation clears the CPU copy. Size it from the
                // actual readback target for captures and isolated previews.
                pixels.resize((width as i64)*(height as i64)*4,0);
                return w_read(id,width,height,pixels);
            }
            w_present(id,width,height);
            w_submit();
            return true;
        } else { return false; }
    }
    return !finish;
}
