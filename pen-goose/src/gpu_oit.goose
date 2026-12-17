// Weighted blended order-independent transparency. Accumulate color and
// remaining visibility in separate targets, then composite in linear light.
import gpu;
import gpu_wire;
import wgsl;
import wgsl_oit;
import asset_data;

struct OitTargets {
    composite: u32 = 0,
    group: u32 = 0,
    accum: u32 = 0,
    reveal: u32 = 0,
    accum_resolve: u32 = 0,
    reveal_resolve: u32 = 0,
    active: bool = false,
    fallback: bool = false,
}

fn oit_program(g: GpuFrame&, dir: const u8[:], assets: const AssetStore&, key: i64) -> u32 {
    if !g.programs[key].checked_oit {
        g.programs[key].checked_oit = true;
        let span = assets.dependencies[key];
        let name = assets.dependency_names[span.start..span.start+span.len];
        var code: u8[>..] = [];
        var variant: u8[>..] = [];
        if load_wgsl(dir,name,code) && derive_oit(code,g.clip_w,variant) {
            g.programs[key].oit = if variant.len == 0 { g.programs[key].shader } else { g_shader(g,variant) };
        }
    }
    return g.programs[key].oit;
}

fn oit_init(g: GpuFrame&, t: OitTargets&, samples: u32) {
    if t.composite != 0 { return; }
    let accum = g_texture(g,g.scene_w,g.scene_h,G_RGBA16F,G_TEX_SAMPLE|G_TEX_DRAW);
    let reveal = g_texture(g,g.scene_w,g.scene_h,G_R8,G_TEX_SAMPLE|G_TEX_DRAW);
    if samples > 1 {
        t.accum_resolve = accum;
        t.reveal_resolve = reveal;
        t.accum = g_id(g);
        t.reveal = g_id(g);
        g_words(g,[G_TEXTURE,t.accum,g.scene_w,g.scene_h,1,1,samples,G_RGBA16F,G_TEX_DRAW,G_D2,
                   G_TEXTURE,t.reveal,g.scene_w,g.scene_h,1,1,samples,G_R8,G_TEX_DRAW,G_D2]);
    } else {
        t.accum = accum;
        t.reveal = reveal;
    }
    let shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/oit_composite.wgsl"));
    let layout = g_id(g);
    t.composite = g_id(g);
    g_words(g,[G_LAYOUT,layout,2,0,G_FS,G_BIND_IMAGE,G_D2,0,1,G_FS,G_BIND_IMAGE,G_D2,0,
               G_PIPELINE,t.composite,shader]);
    g_blob(g,"vs_main");
    g_words(g,[shader]);
    g_blob(g,"fs_main");
    g_words(g,[1,layout,0,4,G_CULL_NONE,1,samples,0,1,G_RGBA16F,G_ALPHA,15]);
    t.group = g_bind_group(g,layout,[accum,reveal]);
}

fn oit_begin(g: GpuFrame&, t: const OitTargets&, depth: u32) {
    g_words(g,[G_BEGIN,2,t.accum,t.accum_resolve,2,0,0,0,0,
               t.reveal,t.reveal_resolve,2,0x3f800000,0,0,0,depth,1,0x3f800000,1]);
}

fn oit_finish(g: GpuFrame&, t: const OitTargets&, color: u32, resolve: u32) {
    g_words(g,[G_END,G_BEGIN,1,color,resolve,1,0,0,0,0,0,G_SET_PIPELINE,t.composite,
               G_SET_GROUP,0,t.group,0,G_DRAW,3,1,0,0,G_END]);
}
