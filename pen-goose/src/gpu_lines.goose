// Pen line extension 65006. Keep segment widths and dash phase in
// pixels, including across connected paths that cross the near plane.
import std;
import binary;
import math;
import math_ext;
import packets;
import protocol;
import viewport;
import gpu_viewport;
import gpu;
import gpu_wire;
import scene_data;

struct LinePass {
    layout: u32 = 0,
    shader: u32 = 0,
    segments: u32 = 0,
    capacity: i64 = 0,
    uniforms: u32[2] = [0;2],
    groups: u32[2] = [0;2],
    pipelines: u32[4] = [0;4],
    first: u32[4] = [0;4],
    count: u32[4] = [0;4],
}

fn line_length(segment: const f32[:], matrix: const f32[:], screen: bool) -> f32 {
    var dx = segment[4]-segment[0];
    var dy = segment[5]-segment[1];
    if !screen {
        var a: f32[4] = [0.0;4];
        var b: f32[4] = [0.0;4];
        for i in 4 {
            a[i] = matrix[i]*segment[0]+matrix[4+i]*segment[1]+matrix[8+i]*segment[2]+matrix[12+i];
            b[i] = matrix[i]*segment[4]+matrix[4+i]*segment[5]+matrix[8+i]*segment[6]+matrix[12+i];
        }
        let d0: f32[3] = [a[3]-1e-6,a[2],a[3]-a[2]];
        let d1: f32[3] = [b[3]-1e-6,b[2],b[3]-b[2]];
        var lo: f32 = 0.0;
        var hi: f32 = 1.0;
        for i in 3 {
            if d0[i] < 0.0 && d1[i] < 0.0 { return 0.0; }
            if d0[i] < 0.0 { lo = max(lo,d0[i]/(d0[i]-d1[i])); }
            else if d1[i] < 0.0 { hi = min(hi,d0[i]/(d0[i]-d1[i])); }
        }
        if lo > hi { return 0.0; }
        let w0 = max(a[3]*(1.0-lo)+b[3]*lo,1e-6);
        let w1 = max(a[3]*(1.0-hi)+b[3]*hi,1e-6);
        dx = ((a[0]*(1.0-hi)+b[0]*hi)/w1-(a[0]*(1.0-lo)+b[0]*lo)/w0)*(0.5*matrix[16]);
        dy = ((a[1]*(1.0-hi)+b[1]*hi)/w1-(a[1]*(1.0-lo)+b[1]*lo)/w0)*(0.5*matrix[17]);
    }
    return sqrt((dx as f64)*(dx as f64)+(dy as f64)*(dy as f64)) as f32;
}

fn line_pipeline(g: GpuFrame&, lines: LinePass&, pass: i64, samples: u32) {
    if lines.pipelines[pass] != 0 { return; }
    let id = g_id(g);
    lines.pipelines[pass] = id;
    g_words(g,[G_PIPELINE,id,lines.shader]); g_blob(g,"vs_line");
    g_words(g,[lines.shader]); g_blob(g,if pass == 0 { "fs_xray" } else { "fs_line" });
    g_words(g,[1,lines.layout,0,5,G_CULL_NONE,1]);
    if pass == 3 { g_words(g,[1,0,1,g.drawing,G_ALPHA,15]); }
    else {
        let compare = if pass == 0 { g_farther(g) } else if pass == 1 { g_nearer_equal(g) } else { G_ALWAYS };
        g_words(g,[samples,G_DEPTH_STENCIL,compare,0,0,0,0,1,G_RGBA16F,G_ALPHA,15]);
    }
}

fn line_collect(data: f32[>..]&, pass: i64, v: const f32[:], view: const f32[:]) {
    var previous: i64 = -1;
    var layer_before: i64 = -1;
    var phase: f32 = 0.0;
    for i in (v.len-2)/16 {
        let at = 2+16*i;
        let s = v[at..at+16];
        let flags = clamp_f64((s[15] as f64)+0.5,0.0,4294967295.0) as! i64;
        let screen = (flags&1) != 0;
        let layer = clamp_f64((s[14] as f64)+0.5,0.0,2.0) as! i64;
        if s[3] <= 0.0 || screen != (pass == 3) || (!screen &&
           ((pass == 0 && layer != 1) || (pass == 1 && layer == 2) || (pass == 2 && layer != 2))) {
            previous = -1;
            continue;
        }
        let feather = max(s[13],0.0);
        if previous < 0 || (flags&2) == 0 || layer != layer_before ||
            v[previous+4] != s[0] || v[previous+5] != s[1] || (!screen && v[previous+6] != s[2]) ||
            v[previous+3] != s[3] || v[previous+7] != s[7] || v[previous+12] != s[12] ||
            max(v[previous+13],0.0) != feather { phase = 0.0; }
        let start = data.len;
        data.append(s[..12]);
        data.append(s[8..12]);
        data.push(s[12]);
        data.push(phase);
        data.push(feather);
        data.push(if screen { 2.0 } else if layer == 1 { 1.0 } else { 0.0 });
        if screen { data[start+2] = 0.0; data[start+6] = 0.0; }
        if s[7] > 0.0 && s[12] > 0.0 {
            let period = s[7]+s[12];
            let length = line_length(s,view,screen);
            let add = length-floor(length/period)*period;
            let wrap = period-add;
            phase = if phase >= wrap { phase-wrap } else { phase+add };
        }
        previous = at;
        layer_before = layer;
    }
}

fn line_prepare(g: GpuFrame&, lines: LinePass&, p: const f32[:], lay: const PacketLayout&, samples: u32,
                inspector: const Viewport&) -> bool {
    lines.count = [0;4];
    var extra: f32[>..] = [];
    viewport_lines(inspector,p,lay,g.width as f32,g.height as f32,extra);
    if lay.extensions_count == 0 && extra.len <= 2 { return false; }
    var data: f32[>..] = [];
    var view: f32[24] = [0.0;24];
    let projection = mat4_from_f32(p,HDR_PROJECTION);
    let camera = mat4_from_f32(p,HDR_VIEW);
    let matrix = mat4_mul(projection,camera);
    write_matrix(view,0,matrix);
    view[16] = g.scene_w as f32;
    view[17] = g.scene_h as f32;
    if extra.len > 2 { view[18] = extra[0]; view[19] = extra[1]; }
    // Hidden X-ray strokes, visible depth-tested strokes, on-top world
    // strokes and finally the full-resolution screen overlay.
    for pass in 4 {
        lines.first[pass] = (data.len/20) as u32;
        var at = lay.extras_end+2;
        while at < p.len {
            let size = p[at+1] as! i64;
            if p[at] == 65006.0 && size >= 18 {
                let v = p[at+2..at+2+size];
                view[18] = clamp_f32(v[0],0.0,1.0);
                view[19] = clamp_f32(v[1],0.0,1.0);
                line_collect(data,pass,v,view);
            }
            at += size+2;
        }
        if extra.len > 2 { line_collect(data,pass,extra,view); }
        if pass == 0 && view[18] <= 0.0 { data.clear(); }
        lines.count[pass] = (data.len/20) as u32-lines.first[pass];
    }
    if data.len == 0 { return false; }
    if lines.layout == 0 {
        lines.layout = g_id(g);
        lines.shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/lines.wgsl"));
        g_words(g,[G_LAYOUT,lines.layout,2,0,G_VS|G_FS,G_BIND_UNIFORM,0,0,1,G_VS,G_BIND_STORAGE,0,0]);
        lines.segments = g_id(g);
        for i in 2 {
            lines.uniforms[i] = g_buffer(g,96,G_BUF_UNIFORM);
            lines.groups[i] = g_id(g);
        }
    }
    if data.len*4 > lines.capacity {
        g_grow_buffer(g,lines.segments,lines.capacity,data.len*4,G_BUF_STORAGE);
        for i in 2 { g_bind(g,lines.groups[i],lines.layout,[lines.uniforms[i],lines.segments]); }
    }
    g_upload(g,lines.segments,0,bytes_of(data[..]));
    for pass in 4 {
        if lines.count[pass] != 0 { line_pipeline(g,lines,pass,samples); }
    }
    let world = lines.first[3] != 0;
    if world {
        if g.reversed_z { view[20] = binary::f32_of_bits(1); }
        g_upload(g,lines.uniforms[0],0,bytes_of(view[..]));
        view[20] = 0.0;
    }
    if lines.count[3] > 0 {
        let identity = mat4_identity();
        write_matrix(view,0,identity);
        view[16] = g.width as f32;
        view[17] = g.height as f32;
        g_upload(g,lines.uniforms[1],0,bytes_of(view[..]));
    }
    return world;
}

fn line_draw(g: GpuFrame&, lines: const LinePass&, pass: i64) {
    if lines.count[pass] == 0 { return; }
    let group = lines.groups[if pass == 3 { 1 } else { 0 }];
    g_words(g,[G_SET_PIPELINE,lines.pipelines[pass],G_SET_GROUP,0,group,0,G_DRAW,8,lines.count[pass],0,lines.first[pass]]);
}
