// Pen 65008 carries rectangles, ellipses and capsules in output pixels.
// Base shapes go behind ordinary sprites and insets. The overlay shares
// the same instance buffer but draws after them, before screen lines.
import std;
import binary;
import protocol;
import viewport;
import gpu_viewport;
import math_ext;
import gpu;
import gpu_wire;

struct ShapePass {
    layout: u32 = 0, pipeline: u32 = 0, group: u32 = 0,
    instances: u32 = 0, capacity: i64 = 0,
    base: u32 = 0, overlay: u32 = 0,
}

fn shape_init(g: GpuFrame&, s: ShapePass&) {
    let shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/render2d_sdf_ui.wgsl"));
    s.layout = g_id(g);
    s.pipeline = g_id(g);
    s.group = g_id(g);
    s.instances = g_id(g);
    g_words(g,[G_LAYOUT,s.layout,2,0,G_VS,G_BIND_UNIFORM,0,0,1,G_VS|G_FS,G_BIND_STORAGE,0,0,
               G_PIPELINE,s.pipeline,shader]);
    g_blob(g,"vs_main");
    g_words(g,[shader]); g_blob(g,"fs_main");
    g_words(g,[1,s.layout,0,4,G_CULL_NONE,1,1,0,1,g.drawing,G_PREMULTIPLIED,15,G_DROP,shader]);
    g.unused_ids.push(shader);
}

fn shape_prepare<Flush>(g: GpuFrame&, s: ShapePass&, p: const f32[:], lay: const PacketLayout&,
                        inspector: const Viewport&) {
    s.base = 0;
    s.overlay = 0;
    if lay.extensions_count == 0 && !inspector.showing { return; }
    var data: f32[>..] = [];
    // Count against the shared budget in original packet order on both
    // passes, even if an earlier record belongs to the opposite layer.
    for layer in 2 {
        var remaining: i64 = 65536;
        var at = lay.extras_end+2;
        while at < p.len && remaining > 0 {
            let start = at+2;
            let size = p[at+1] as! i64;
            at = start+size;
            if p[start-2] != 65008.0 { continue; }
            let n = min(size/36,remaining);
            remaining -= n;
            for i in n {
                let v = p[start+i*36..start+i*36+36];
                let kind = clamp_f64((v[24] as f64)+0.5,0.0,31.0) as! u32;
                if (kind >= 16) != (layer == 1) { continue; }
                let gradient = clamp_f64((v[26] as f64)+0.5,0.0,2.0) as! u32;
                let offset = data.len;
                data.append(v);
                data[offset+24] = binary::f32_of_bits(min(kind&15,2));
                data[offset+25] = max(v[25],0.0);
                data[offset+26] = binary::f32_of_bits(gradient);
                data[offset+30] = max(v[30],0.0);
                data[offset+31] = max(v[31],0.0);
                data.append([0.5,0.5,0.0,0.0]);
            }
        }
        if layer == 0 { s.base = (data.len/40) as u32; }
    }
    viewport_hud(inspector,lay,g.width as f32,g.height as f32,data);
    if data.len == 0 { return; }
    s.overlay = (data.len/40) as u32-s.base;
    if s.pipeline == 0 { shape_init(g,s); }
    if data.len*4 > s.capacity {
        g_grow_buffer(g,s.instances,s.capacity,data.len*4,G_BUF_STORAGE);
        g_bind(g,s.group,s.layout,[g.screen,s.instances]);
    }
    var offset: i64 = 0;
    while offset < data.len {
        let end = min(offset+G_CHUNK/4,data.len);
        if g.bytes.len+4*(end-offset) >= G_CHUNK { Flush(g); }
        g_upload(g,s.instances,(offset*4) as u32,bytes_of(data[offset..end]));
        offset = end;
    }
}

fn shape_draw(g: GpuFrame&, s: const ShapePass&, first: u32, count: u32) {
    if count == 0 { return; }
    g_words(g,[G_BEGIN,1,g.target,0,1,0,0,0,0,0,G_SET_PIPELINE,s.pipeline,
               G_SET_GROUP,0,s.group,0,G_DRAW,6,count,0,first,G_END]);
}
