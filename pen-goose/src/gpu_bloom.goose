// Glare pyramid in exposed linear light. The downsample and additive
// reconstruction reuse the engine's full-screen WGSL.
import std;
import gpu;
import gpu_wire;
import gpu_opaque;

struct GpuBloom {
    levels: i64 = 0,
    first: u32 = 0,
    down: u32 = 0,
    up: u32 = 0,
    images: u32[6] = [0;6],
    inputs: u32[6] = [0;6],
    outputs: u32[6] = [0;6],
}

fn bloom_shader(g: GpuFrame&, source: const u8[:], first: bool) -> u32 {
    var code: u8[>..] = [];
    var pos: i64 = 0;
    while pos < source.len {
        let start = find(source[pos..],"${");
        if start < 0 { code.append(source[pos..]); break; }
        code.append(source[pos..pos+start]);
        pos += start+2;
        let end = find(source[pos..],"}");
        if end < 0 { abort("unterminated bloom shader replacement"); }
        let key = source[pos..pos+end];
        if key == "bloomVertex" { code.append(embed_file("../../crates/pen-render/src/shaders/bloom_vertex.wgsl")); }
        else if key == "weight" {
            if first { code.append("1.0 / (1.0 + brightness(color))"); }
            else { code.append("1.0"); }
        } else if key == "exposure" {
            if first {
                code.append(embed_file("../../crates/pen-render/src/shaders/transfer.wgsl"));
                code.append("\n@group(0) @binding(2) var<storage, read> exposure: array<f32,4>;\n");
                code.append("fn convert(c: vec3f) -> vec3f { return min(srgb_decode(exposed(c,exposure[0])),vec3f(32.0)); }");
            } else { code.append("fn convert(c: vec3f) -> vec3f { return c; }"); }
        } else { abort("unknown bloom shader replacement"); }
        pos += end+1;
    }
    return g_shader(g,code);
}

fn bloom_init(g: GpuFrame&, b: GpuBloom&, source: u32, exposure: u32) {
    let a = g_id(g);
    let z = g_id(g);
    g_words(g,[G_LAYOUT,a,3,0,G_FS,G_BIND_IMAGE,G_D2,0,1,G_FS,G_BIND_SAMPLER,0,0,2,G_FS,G_BIND_STORAGE,0,0,
               G_LAYOUT,z,2,0,G_FS,G_BIND_IMAGE,G_D2,0,1,G_FS,G_BIND_SAMPLER,0,0]);
    let reduce = embed_file("../../crates/pen-render/src/shaders/bloom_down.wgsl");
    let expand = embed_file("../../crates/pen-render/src/shaders/bloom_up.wgsl");
    let first = bloom_shader(g,reduce,true);
    let down = bloom_shader(g,reduce,false);
    let up = bloom_shader(g,expand,false);
    b.first = g_screen_pipeline(g,first,a,G_RGBA16F,1,G_REPLACE);
    b.down = g_screen_pipeline(g,down,z,G_RGBA16F,1,G_REPLACE);
    b.up = g_screen_pipeline(g,up,z,G_RGBA16F,1,G_ADD);
    var w = (g.post_w+1)/2;
    var h = (g.post_h+1)/2;
    b.inputs[0] = g_bind_group(g,a,[source,g.linear,exposure]);
    for i in 6 {
        b.images[i] = g_texture(g,w,h,G_RGBA16F,G_TEX_SAMPLE|G_TEX_DRAW);
        if i > 0 {
            b.inputs[i] = g_bind_group(g,z,[b.images[i-1],g.linear]);
            b.outputs[i] = g_bind_group(g,z,[b.images[i],g.linear]);
        }
        b.levels += 1;
        w /= 2;
        h /= 2;
        if min(w,h) < 4 { break; }
    }
}

fn bloom_pass(g: GpuFrame&, b: const GpuBloom&) {
    g_fullscreen(g,b.images[0],b.first,b.inputs[0]);
    for i in 1..b.levels { g_fullscreen(g,b.images[i],b.down,b.inputs[i]); }
    var i = b.levels-1;
    while i > 0 {
        g_words(g,[G_BEGIN,1,b.images[i-1],0,1,0,0,0,0,0,G_SET_PIPELINE,b.up,
                   G_SET_GROUP,0,b.outputs[i],0,G_DRAW,3,1,0,0,G_END]);
        i -= 1;
    }
}
