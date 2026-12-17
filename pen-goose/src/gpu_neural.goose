// RayDenoiser net8rq on Pen's Vulkan WebGPU device. Resources follow the
// ray grid's lifetime, including resize, scene changes and split views.
import std;
import os;
import gpu;
import gpu_wire;
import gpu_reservoir;
import neural_model;

struct NeuralFilter {
    pack: ReservoirPass = ReservoirPass {}, resolve: ReservoirPass = ReservoirPass {},
    conv: ReservoirPass = ReservoirPass {},
    uniform: u32 = 0, input: u32 = 0, result: u32 = 0, output: u32 = 0,
    groups: u32[16] = [0;16],
    history: u32[2] = [0;2], short: u32[2] = [0;2],
}

fn neural_fits(w: u32, h: u32, limit: u32) -> bool {
    let pixels = ((w as i64+15)/16)*((h as i64+15)/16)*256;
    // At most 121 bytes of activations and 40 bytes of history/output per pixel.
    if pixels > 2200000 || pixels*32 > limit as i64 {
        write_stderr("RayDenoiser: ray grid exceeds inference budget, using SVGF\n");
        return false;
    }
    return true;
}

fn neural_init(g: GpuFrame&, n: NeuralFilter&, w: u32, h: u32) {
    let u = G_BIND_UNIFORM;
    let s = G_BIND_STORAGE;
    let m = G_BIND_MUTABLE;
    let t = G_BIND_FLOAT;
    let o = G_RGBA16F;
    let pw = (w+15)/16*16;
    let ph = (h+15)/16*16;
    let pixels = (pw as i64)*(ph as i64);
    let params = g.neural_weights[..];
    let weights = g_buffer(g,params.len,G_BUF_STORAGE);
    g_upload(g,weights,0,params);
    var buffers: u32[6] = [0;6];
    for stride,i in STRIDES { buffers[i] = g_buffer(g,pixels/256*stride,G_BUF_STORAGE); }
    n.input = buffers[0];
    n.result = buffers[LAYERS[15].buffers[2]];
    n.conv = sample_pass(g,g_shader(g,embed_file("neural_conv.wgsl")),"conv",[u,s,s,s,m],[0,1,2,3,4]);
    for layer,i in LAYERS {
        let config = g_buffer(g,48,G_BUF_UNIFORM);
        g_words(g,[G_UPLOAD,config,0,48,pw>>layer.level,ph>>layer.level,
                   layer.groups[0],layer.groups[1],layer.groups[2],layer.offset,layer.modes[0],layer.modes[1]]);
        g_floats(g,[layer.ratios[0],layer.ratios[1],layer.ratios[2],0.0]);
        n.groups[i] = g_bind_group(g,n.conv.layout,[config,weights,buffers[layer.buffers[0]],
                                                     buffers[layer.buffers[1]],buffers[layer.buffers[2]]]);
    }
    n.uniform = g_buffer(g,32,G_BUF_UNIFORM);
    n.pack = sample_pass(g,g_shader(g,embed_file("neural_pack.wgsl")),"pack_inputs",
                         [u,t,t,t,t,t,t,t,m],[0,1,2,3,4,5,6,7,8]);
    n.resolve = sample_pass(g,g_shader(g,embed_file("neural_resolve.wgsl")),"resolve",
                            [u,t,t,t,t,t,t,s,t,t,o,o,o],[0,1,2,3,4,5,6,7,8,9,10,11,12]);
    for i in 2 {
        n.history[i] = reservoir_image(g,w,h,o);
        n.short[i] = reservoir_image(g,w,h,o);
    }
    n.output = reservoir_image(g,w,h,o);
    write_stderr(str("RayDenoiser: Vulkan net8rq, 16 layers, ",w,"x",h,"\n"));
}

fn neural_run(g: GpuFrame&, n: const NeuralFilter&, w: u32, h: u32, i: i64,
              z: const u32[:], normals: const u32[:], motion: u32, albedo: u32, rays: const Reservoirs&,
              reset: bool, probes: bool, focal: f32) {
    let pw = (w+15)/16*16;
    let ph = (h+15)/16*16;
    // Reservoir images retain their last values when a pass is skipped.
    var channels: u32 = if probes { 0 } else { 1 };
    if rays.has_direct { channels |= 2; }
    g_words(g,[G_UPLOAD,n.uniform,0,32,w,h,pw,ph,if reset { 1 } else { 0 },channels]);
    g_floats(g,[INPUT_SCALE,abs(focal)*(h as f32)*0.5]);
    sample_run(g,n.pack,[n.uniform,z[i],normals[i],motion,albedo,rays.indirect,rays.direct,rays.reflection,n.input],
               pw/8,ph/8);
    for layer,k in LAYERS {
        g_words(g,[G_DISPATCH,n.conv.pipeline,1,n.groups[k],
                   ((pw>>layer.level)+7)/8,((ph>>layer.level)+7)/8,(layer.groups[2]+7)/8]);
    }
    sample_run(g,n.resolve,[n.uniform,z[i],normals[i],motion,albedo,z[1-i],normals[1-i],n.result,
                            n.history[1-i],n.short[1-i],n.history[i],n.short[i],n.output],(w+7)/8,(h+7)/8);
}
