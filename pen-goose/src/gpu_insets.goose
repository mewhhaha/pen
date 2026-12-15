// An inset has its own camera and light, a transparent MSAA picture,
// and a placement between two runs of HUD sprites.
import std;
import math;
import math_ext;
import packets;
import protocol;
import scene_data;
import gpu;
import gpu_wire;

struct InsetRenderer {
    layout: u32 = 0,
    pipeline: u32 = 0,
    nearest: u32 = 0,
}

struct InsetTarget {
    scene: u32 = 0,
    sky: u32 = 0,
    camera: u32 = 0,
    placement: u32 = 0,
    group: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    pixelated: bool = false,
    reversed_z: bool = false,
    color: u32 = 0,
    multisample: u32 = 0,
    depth: u32 = 0,
    first: i64 = 0,
    count: i64 = 0,
    after: i64 = 0,
}

fn inset_init(g: GpuFrame&, ir: InsetRenderer&) {
    let source = embed_file("../../crates/pen-render/src/shaders/composite.wgsl");
    let mark = "${tonedWgsl}";
    let pos = find(source,mark);
    var code: u8[>..] = [];
    code.append(source[0..pos]);
    code.append(embed_file("../../crates/pen-render/src/shaders/toned.wgsl"));
    code.append(source[pos+mark.len..]);
    let shader = g_shader(g,code);
    ir.layout = g_id(g);
    ir.pipeline = g_id(g);
    ir.nearest = g_sampler(g,1,1,1,0);
    g_words(g,[G_LAYOUT,ir.layout,3,0,G_VS,G_BIND_UNIFORM,0,0,
               1,G_FS,G_BIND_IMAGE,G_D2,0,2,G_FS,G_BIND_SAMPLER,0,0]);
    g_words(g,[G_PIPELINE,ir.pipeline,shader]);
    g_blob(g,"vertex");
    g_words(g,[shader]);
    g_blob(g,"fragment");
    g_words(g,[1,ir.layout,0,4,G_CULL_NONE,1,1,0,1,g.drawing,G_PREMULTIPLIED,15]);
}

fn inset_target(g: GpuFrame&, ir: const InsetRenderer&, t: InsetTarget&, p: const f32[:],
                lay: const PacketLayout&, at: i64) -> bool {
    let x = p[at+LANE_INSET_X];
    let y = p[at+LANE_INSET_Y];
    let w: f64 = p[at+LANE_INSET_WIDTH];
    let h: f64 = p[at+LANE_INSET_HEIGHT];
    if w <= 0.0 || h <= 0.0 || x >= g.width as f32 || y >= g.height as f32 ||
       x+w <= 0.0 || y+h <= 0.0 { return false; }
    let pixel: f64 = p[at+LANE_INSET_PIXEL_SIZE];
    let pixelated = pixel > 0.0;
    var scale: f64 = if pixelated { 1.0/max_f64(pixel,1.0) } else { 2.0 };
    scale = min_f64(scale,min_f64(4096.0/w,4096.0/h));
    scale = min_f64(scale,sqrt((3840.0*2160.0)/(w*h)));
    let width = max_f64(1.0,ceil(w*scale)) as! u32;
    let height = max_f64(1.0,ceil(h*scale)) as! u32;
    if t.scene == 0 {
        t.scene = g_buffer(g,SCENE_LANES*4,G_BUF_UNIFORM);
        t.sky = g_buffer(g,112*4,G_BUF_UNIFORM);
        t.placement = g_buffer(g,32,G_BUF_UNIFORM);
        t.group = g_id(g);
        t.color = g_id(g);
        t.multisample = g_id(g);
        t.depth = g_id(g);
    }
    if width != t.width || height != t.height || pixelated != t.pixelated {
        t.width = width;
        t.height = height;
        t.pixelated = pixelated;
        let sampler = if pixelated { ir.nearest } else { g.linear };
        g_words(g,[G_TEXTURE,t.color,width,height,1,1,1,G_RGBA16F,G_TEX_SAMPLE|G_TEX_DRAW,G_D2,
                   G_TEXTURE,t.multisample,width,height,1,1,4,G_RGBA16F,G_TEX_DRAW,G_D2,
                   G_TEXTURE,t.depth,width,height,1,1,4,G_DEPTH_STENCIL,G_TEX_DRAW,G_D2,
                   G_GROUP,t.group,ir.layout,3,0,t.placement,0,0,1,t.color,0,0,2,sampler,0,0]);
    }
    var camera: f32[SCENE_LANES] = [0.0;SCENE_LANES];
    camera_uniform(camera,p,lay,at+LANE_INSET_VIEW,at+LANE_INSET_AMBIENT);
    var light: f32[112] = [0.0;112];
    flat_ambient(light,p[at+LANE_INSET_AMBIENT..at+LANE_INSET_AMBIENT+3]);
    g_upload(g,t.scene,0,bytes_of(camera[..]));
    g_upload(g,t.sky,0,bytes_of(light[..]));
    g_words(g,[G_UPLOAD,t.placement,0,32]);
    g_floats(g,p[at..at+4]);
    g_floats(g,[g.width as f32,g.height as f32,1.0,1.0]);
    t.after = min(lay.sprites_count,p[at+LANE_INSET_AFTER_SPRITES] as! i64);
    return true;
}
