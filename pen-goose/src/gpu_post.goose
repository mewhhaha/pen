// Display transform after the HDR mesh pass. Share the authored WGSL
// with Pen so the transfer function and tone curves use the same math.
import std;
import packets;
import gpu_wire;
import gpu;
import gpu_bloom;
import gpu_effects;

struct GpuPost {
    meter: Metering = Metering {},
    bloom: GpuBloom = GpuBloom {},
    effects: GpuEffects = GpuEffects {},
    layout: u32 = 0,
    table_layout: u32 = 0,
    marks: u32 = 0,
    tone_pipeline: u32 = 0,
    tone_group: u32 = 0,
    toned_group: u32 = 0,
    toned: u32 = 0,
    filtered: u32 = 0,
    filtered_group: u32 = 0,
    filtered_source: u32 = 0,
    present: u32 = 0,
    grade: u32 = 0,
    exposure: u32 = 0,
    group: u32 = 0,
    tables: u32 = 0,
    pipeline: u32 = 0,
}

fn display_shader(peak: f32, source: const u8[:], samples: u32, code: u8[>..]&) {
    var pos: i64 = 0;
    while pos < source.len {
        let start = find(source[pos..],"${");
        if start < 0 { code.append(source[pos..]); break; }
        code.append(source[pos..pos+start]);
        pos += start+2;
        let end = find(source[pos..],"}");
        if end < 0 { abort("unterminated display shader replacement"); }
        let key = source[pos..pos+end];
        if key == "marks_texture" {
            if samples == 4 { code.append("texture_multisampled_2d<u32>"); }
            else { code.append("texture_2d<u32>"); }
        }
        else if key == "marks_samples" { code.append(str(samples)); }
        else if key == "fullscreen" { code.append(embed_file("../../crates/pen-render/src/shaders/fullscreen.wgsl")); }
        else if key == "transfer" { code.append(embed_file("../../crates/pen-render/src/shaders/transfer.wgsl")); }
        else if key == "grade" { code.append(embed_file("../../crates/pen-render/src/shaders/grade.wgsl")); }
        else if key == "fxaa" { code.append(embed_file("../../crates/pen-render/src/shaders/fxaa.wgsl")); }
        else if key == "tonedWgsl" {
            if peak <= 1.0 {
                code.append(embed_file("../../crates/pen-render/src/shaders/toned.wgsl"));
            } else {
                // pen-render's HDR shoulder is expressed in encoded light.
                let rounded = floor((peak as f64)*100000.0+0.5)/100000.0;
                format(code,"fn toned(color: vec3f) -> vec3f {\n",
                       "  let shoulder = 0.9;\n  let peak: f32 = ",rounded,";\n",
                       "  let d = peak - shoulder;\n",
                       "  let rolled = peak - d*d / (max(color,vec3f(shoulder))+d-shoulder);\n",
                       "  return select(color,rolled,color > vec3f(shoulder));\n}\n");
            }
            code.append("\n");
            code.append(embed_file("../out/tonemap-suite.wgsl"));
        } else { abort("unknown display shader replacement"); }
        pos += end+1;
    }
}

fn display_init(g: GpuFrame&, post: GpuPost&, source: u32, blank: u32, depth: u32, samples: u32) {
    var code: u8[>..] = [];
    display_shader(g.peak,embed_file("../../crates/pen-render/src/shaders/present.wgsl"),samples,code);
    let fs = g_shader(g,code);
    let layout = g_id(g);
    let tables = g_id(g);
    post.layout = layout;
    post.table_layout = tables;
    let ms: u32 = if samples > 1 { 1 } else { 0 };
    g_words(g,[G_LAYOUT,layout,7,
               0,G_FS,G_BIND_UNIFORM,0,0,
               1,G_FS,G_BIND_IMAGE,G_D2,0,
               2,G_FS,G_BIND_SAMPLER,0,0,
               3,G_FS,G_BIND_UINT,G_D2,ms,
               4,G_FS,G_BIND_IMAGE,G_D2,0,
               5,G_FS,G_BIND_UNIFORM,0,0,
               6,G_FS,G_BIND_STORAGE,0,0,
               G_LAYOUT,tables,2,0,G_FS,G_BIND_IMAGE,G_D2,0,1,G_FS,G_BIND_IMAGE,G_D2,0]);
    post.present = g_buffer(g,64,G_BUF_UNIFORM);
    post.grade = g_buffer(g,112,G_BUF_UNIFORM);
    if post.exposure == 0 { post.exposure = g_buffer(g,16,G_BUF_STORAGE); }
    bloom_init(g,post.bloom,source,post.exposure);
    post.marks = g_id(g);
    g_words(g,[G_VIEW,post.marks,depth,G_STENCIL,G_D2,2,0,1,0,1]);
    post.group = g_bind_group(g,layout,[post.present,source,g.linear,post.marks,post.bloom.images[0],post.grade,post.exposure]);
    post.tables = g_bind_group(g,tables,[blank,blank]);
    post.pipeline = g_id(g);
    g_words(g,[G_PIPELINE,post.pipeline,fs]);
    g_blob(g,"vertex");
    g_words(g,[fs]);
    g_blob(g,"fragment");
    g_words(g,[2,layout,tables,0,4,G_CULL_NONE,1,1,0,1,g.drawing,G_REPLACE,15]);
}

// Grade the unfiltered scene before running FXAA over it.
fn display_tone(g: GpuFrame&, post: GpuPost&, source: u32) {
    if post.tone_pipeline == 0 {
        var code: u8[>..] = [];
        display_shader(g.peak,embed_file("../../crates/pen-render/src/shaders/tonemap.wgsl"),1,code);
        let fs = g_shader(g,code);
        let layout = g_id(g);
        g_words(g,[G_LAYOUT,layout,6,0,G_FS,G_BIND_UNIFORM,0,0,1,G_FS,G_BIND_IMAGE,G_D2,0,
                   2,G_FS,G_BIND_SAMPLER,0,0,3,G_FS,G_BIND_IMAGE,G_D2,0,4,G_FS,G_BIND_UNIFORM,0,0,
                   5,G_FS,G_BIND_STORAGE,0,0]);
        post.toned = g_texture(g,g.post_w,g.post_h,G_RGBA16F,G_TEX_SAMPLE|G_TEX_DRAW);
        post.tone_group = g_bind_group(g,layout,[post.present,source,g.linear,post.bloom.images[0],post.grade,post.exposure]);
        post.toned_group = g_bind_group(g,post.layout,[
            post.present,post.toned,g.linear,post.marks,post.bloom.images[0],post.grade,post.exposure]);
        post.tone_pipeline = g_id(g);
        g_words(g,[G_PIPELINE,post.tone_pipeline,fs]);
        g_blob(g,"vertex");
        g_words(g,[fs]);
        g_blob(g,"fragment");
        g_words(g,[2,layout,post.table_layout,0,4,G_CULL_NONE,1,1,0,1,G_RGBA16F,G_REPLACE,15]);
    }
    g_words(g,[G_BEGIN,1,post.toned,0,2,0,0,0,0,0,G_SET_PIPELINE,post.tone_pipeline,
               G_SET_GROUP,0,post.tone_group,0,G_SET_GROUP,1,post.tables,0,G_DRAW,3,1,0,0,G_END]);
}

fn grade_active(p: const f32[:]) -> f32 {
    if p[HDR_GRADE_TEMPERATURE] != 0.0 || p[HDR_GRADE_TINT] != 0.0 ||
       p[HDR_GRADE_EXPOSURE] != 0.0 || p[HDR_GRADE_CONTRAST] != 1.0 ||
       p[HDR_GRADE_SATURATION] != 1.0 || p[HDR_GRADE_VIBRANCE] != 0.0 ||
       p[HDR_GRADE_VIGNETTE] != 0.0 { return 1.0; }
    for i in 3 {
        if p[HDR_GRADE_LIFT+i] != 0.0 || p[HDR_GRADE_GAMMA+i] != 1.0 || p[HDR_GRADE_GAIN+i] != 1.0 { return 1.0; }
    }
    return 0.0;
}

fn post_present(g: GpuFrame&, post: GpuPost&, source: u32, blank: u32, depth: u32,
                samples: u32, filters: bool, p: const f32[:], offset: const f32[:]) {
    if post.pipeline == 0 { display_init(g,post,source,blank,depth,samples); }
    let dx: f32 = 1.0/(g.width as f32);
    let dy: f32 = 1.0/(g.height as f32);
    var share: f32 = 0.0;
    if p[HDR_QUALITY_BLOOM] > 0.0 { share = 0.05/(post.bloom.levels as f32); }
    let effects: f32 = if p[HDR_QUALITY_EFFECTS] > 0.0 && !filters { 1.0 } else { 0.0 };
    g_words(g,[G_UPLOAD,post.present,0,64]);
    let easu: f32 = if g.post_w < g.width || g.post_h < g.height { 1.0 } else { 0.0 };
    let pre_tone = max(easu,p[HDR_QUALITY_FXAA]);
    let sx: f32 = 1.0/(g.post_w as f32);
    let sy: f32 = 1.0/(g.post_h as f32);
    g_floats(g,[dx,dy,p[HDR_BLUR]*effects,easu,sx,sy,p[HDR_QUALITY_FXAA],pre_tone,
                p[HDR_ABERRATION]*dx/dy*effects,p[HDR_ABERRATION+1]*effects,
                g.scene_w as f32,g.scene_h as f32,share,0.95,offset[0]*(g.scene_w as f32),offset[1]*(g.scene_h as f32)]);
    g_words(g,[G_UPLOAD,post.grade,0,112]);
    g_floats(g,p[HDR_GRADE_TEMPERATURE..HDR_GRADE_VIBRANCE+1]);
    g_floats(g,[p[HDR_GRADE_LUT_WEIGHT]]);
    for i in 3 {
        let pos = HDR_GRADE_LIFT+3*i;
        g_floats(g,p[pos..pos+3]);
        g_floats(g,[0.0]);
    }
    g_floats(g,[0.0,0.0,0.0,grade_active(p),p[HDR_GRADE_VIGNETTE],p[HDR_GRADE_VIGNETTE_RADIUS],p[HDR_GRADE_TONEMAP],g.peak]);
    meter_picture(g,post.meter,source,post.exposure,p);
    if share > 0.0 { bloom_pass(g,post.bloom); }
    var group = post.group;
    if pre_tone > 0.0 {
        display_tone(g,post,source);
        group = post.toned_group;
    }
    g_words(g,[G_BEGIN,1,g.target,0,2,0,0,0,0,0,G_SET_PIPELINE,post.pipeline,
               G_SET_GROUP,0,group,0,G_SET_GROUP,1,post.tables,0,G_DRAW,3,1,0,0,G_END]);
}


// Blur and stencil-masked channel shifts apply once, after scene filters.
fn post_filtered(g: GpuFrame&, post: GpuPost&, p: const f32[:]) {
    if p[HDR_QUALITY_EFFECTS] <= 0.0 ||
       (p[HDR_BLUR] == 0.0 && p[HDR_ABERRATION] == 0.0 && p[HDR_ABERRATION+1] == 0.0) { return; }
    if post.filtered == 0 {
        post.filtered = g_buffer(g,64,G_BUF_UNIFORM);
        post.filtered_source = g_texture(g,g.width,g.height,g.drawing,G_TEX_UPLOAD|G_TEX_SAMPLE);
        post.filtered_group = g_bind_group(g,post.layout,[
            post.filtered,post.filtered_source,g.linear,post.marks,post.bloom.images[0],post.grade,post.exposure]);
    }
    let dx: f32 = 1.0/(g.width as f32);
    let dy: f32 = 1.0/(g.height as f32);
    g_words(g,[G_UPLOAD,post.filtered,0,64]);
    g_floats(g,[dx,dy,p[HDR_BLUR],0.0,dx,dy,0.0,1.0,p[HDR_ABERRATION]*dx/dy,p[HDR_ABERRATION+1],
                g.width as f32,g.height as f32,0.0,0.0,0.0,0.0]);
    g_words(g,[G_COPY,g.target,post.filtered_source,g.width,g.height,0,0,
               G_BEGIN,1,g.target,0,2,0,0,0,0,0,G_SET_PIPELINE,post.pipeline,
               G_SET_GROUP,0,post.filtered_group,0,G_SET_GROUP,1,post.tables,0,G_DRAW,3,1,0,0,G_END]);
}

// Exposure is shared by bloom and presentation. Meter the resolved scene
// on the device and carry the previous stops across pictures, never on a
// CPU readback path.
struct Metering {
    histogram: u32 = 0,
    parameters: u32 = 0,
    rates: u32 = 0,
    bins: u32 = 0,
    adapt: u32 = 0,
    counting: u32 = 0,
    adapting: u32 = 0,
    reset: bool = false,
}

fn init_meter(g: GpuFrame&, m: Metering&, image: u32, state: u32) {
    var code: u8[>..] = [];
    display_shader(g.peak,embed_file("../../crates/pen-render/src/shaders/meter.wgsl"),1,code);
    let measure = g_shader(g,code);
    let adapt = g_shader(g,embed_file("../../crates/pen-render/src/shaders/adapt.wgsl"));
    m.histogram = g_buffer(g,256*4,G_BUF_STORAGE);
    m.parameters = g_buffer(g,16,G_BUF_UNIFORM);
    m.rates = g_buffer(g,48,G_BUF_UNIFORM);
    let l = g_id(g);
    let a = g_id(g);
    g_words(g,[G_LAYOUT,l,3,0,G_CS,G_BIND_UNIFORM,0,0,1,G_CS,G_BIND_IMAGE,G_D2,0,2,G_CS,G_BIND_MUTABLE,0,0,
               G_LAYOUT,a,3,0,G_CS,G_BIND_UNIFORM,0,0,1,G_CS,G_BIND_STORAGE,0,0,2,G_CS,G_BIND_MUTABLE,0,0]);
    m.bins = g_compute(g,measure,"bins",[l]);
    m.adapt = g_compute(g,adapt,"exposure_step",[a]);
    m.counting = g_bind_group(g,l,[m.parameters,image,m.histogram]);
    m.adapting = g_bind_group(g,a,[m.rates,m.histogram,state]);
}

fn meter_picture(g: GpuFrame&, m: Metering&, image: u32, state: u32, p: const f32[:]) {
    let stops = p[HDR_EXPOSURE_COMPENSATION];
    if p[HDR_EXPOSURE_AUTO] == 0.0 {
        g_words(g,[G_UPLOAD,state,0,16]);
        g_floats(g,[stops,0.0,1.0,stops]);
        return;
    }
    if m.bins == 0 { init_meter(g,m,image,state); }
    let low = p[HDR_EXPOSURE_RANGE_LOW];
    let high = p[HDR_EXPOSURE_RANGE_HIGH];
    let cut: f32 = if m.reset || p[HDR_EXPOSURE_CUT] > 0.0 { 1.0 } else { 0.0 };
    m.reset = false;
    g_words(g,[G_UPLOAD,m.parameters,0,16]);
    g_floats(g,[low,256.0/(high-low),p[HDR_EXPOSURE_CENTRE],0.0]);
    g_words(g,[G_UPLOAD,m.rates,0,48]);
    g_floats(g,[low,high,p[HDR_EXPOSURE_LOW],p[HDR_EXPOSURE_HIGH],
                stops,p[HDR_EXPOSURE_MIN],p[HDR_EXPOSURE_MAX],p[HDR_EXPOSURE_TARGET],
                p[HDR_EXPOSURE_BRIGHTEN],p[HDR_EXPOSURE_DARKEN],p[HDR_EXPOSURE_DT],cut]);
    let empty: u32[256] = [0;256];
    g_upload(g,m.histogram,0,bytes_of(empty[..]));
    g_words(g,[G_DISPATCH,m.bins,1,m.counting,(g.post_w+15)/16,(g.post_h+15)/16,1,
               G_DISPATCH,m.adapt,1,m.adapting,1,1,1]);
}
