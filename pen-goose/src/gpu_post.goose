// Display transform after the HDR mesh pass. Share the authored WGSL
// with Pen so the transfer function and tone curves use the same math.
import std;
import packets;
import gpu_wire;
import gpu;

struct GpuPost {
    present: u32 = 0,
    grade: u32 = 0,
    exposure: u32 = 0,
    group: u32 = 0,
    tables: u32 = 0,
    pipeline: u32 = 0,
}

fn display_shader(code: u8[>..]&) {
    let source = embed_file("../../crates/pen-render/src/shaders/present.wgsl");
    var pos: i64 = 0;
    while pos < source.len {
        let start = find(source[pos..],"${");
        if start < 0 { code.append(source[pos..]); break; }
        code.append(source[pos..pos+start]);
        pos += start+2;
        let end = find(source[pos..],"}");
        if end < 0 { abort("unterminated display shader replacement"); }
        let key = source[pos..pos+end];
        if key == "marks_texture" { code.append("texture_2d<u32>"); }
        else if key == "marks_samples" { code.append("1"); }
        else if key == "fullscreen" { code.append(embed_file("../../crates/pen-render/src/shaders/fullscreen.wgsl")); }
        else if key == "transfer" { code.append(embed_file("../../crates/pen-render/src/shaders/transfer.wgsl")); }
        else if key == "grade" { code.append(embed_file("../../crates/pen-render/src/shaders/grade.wgsl")); }
        else if key == "fxaa" { code.append(embed_file("../../crates/pen-render/src/shaders/fxaa.wgsl")); }
        else if key == "tonedWgsl" {
            code.append(embed_file("../../crates/pen-render/src/shaders/toned.wgsl"));
            code.append("\n");
            code.append(embed_file("../out/tonemap-suite.wgsl"));
        } else { abort("unknown display shader replacement"); }
        pos += end+1;
    }
}

fn display_init(g: GpuFrame&, post: GpuPost&, source: u32, blank: u32) {
    var code: u8[>..] = [];
    display_shader(code);
    let fs = g_shader(g,code);
    let layout = g_id(g);
    let tables = g_id(g);
    g_words(g,[G_LAYOUT,layout,7,
               0,G_FS,G_BIND_UNIFORM,0,0,
               1,G_FS,G_BIND_IMAGE,G_D2,0,
               2,G_FS,G_BIND_SAMPLER,0,0,
               3,G_FS,G_BIND_UINT,G_D2,0,
               4,G_FS,G_BIND_IMAGE,G_D2,0,
               5,G_FS,G_BIND_UNIFORM,0,0,
               6,G_FS,G_BIND_STORAGE,0,0,
               G_LAYOUT,tables,2,0,G_FS,G_BIND_IMAGE,G_D2,0,1,G_FS,G_BIND_IMAGE,G_D2,0]);
    post.present = g_buffer(g,64,G_BUF_UNIFORM);
    post.grade = g_buffer(g,112,G_BUF_UNIFORM);
    post.exposure = g_buffer(g,16,G_BUF_STORAGE);
    let marks = g_texture(g,1,1,G_R8UINT,G_TEX_SAMPLE);
    post.group = g_bind_group(g,layout,[post.present,source,g.linear,marks,blank,post.grade,post.exposure]);
    post.tables = g_bind_group(g,tables,[blank,blank]);
    post.pipeline = g_id(g);
    g_words(g,[G_PIPELINE,post.pipeline,fs]);
    g_blob(g,"vertex");
    g_words(g,[fs]);
    g_blob(g,"fragment");
    g_words(g,[2,layout,tables,0,4,G_CULL_NONE,1,1,0,1,G_RGBA8,G_REPLACE,15]);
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

fn post_present(g: GpuFrame&, post: GpuPost&, source: u32, blank: u32, p: const f32[:]) {
    if post.pipeline == 0 { display_init(g,post,source,blank); }
    let dx: f32 = 1.0/(g.width as f32);
    let dy: f32 = 1.0/(g.height as f32);
    g_words(g,[G_UPLOAD,post.present,0,64]);
    g_floats(g,[dx,dy,p[HDR_BLUR],0.0,dx,dy,p[HDR_QUALITY_FXAA],0.0,
                p[HDR_ABERRATION],p[HDR_ABERRATION+1],0.0,0.0,0.0,1.0,0.0,0.0]);
    g_words(g,[G_UPLOAD,post.grade,0,112]);
    g_floats(g,p[HDR_GRADE_TEMPERATURE..HDR_GRADE_VIBRANCE+1]);
    g_floats(g,[p[HDR_GRADE_LUT_WEIGHT]]);
    for i in 3 {
        let pos = HDR_GRADE_LIFT+3*i;
        g_floats(g,p[pos..pos+3]);
        g_floats(g,[0.0]);
    }
    g_floats(g,[0.0,0.0,0.0,grade_active(p),p[HDR_GRADE_VIGNETTE],p[HDR_GRADE_VIGNETTE_RADIUS],p[HDR_GRADE_TONEMAP],1.0]);
    g_words(g,[G_UPLOAD,post.exposure,0,16]);
    g_floats(g,[p[HDR_EXPOSURE_COMPENSATION],0.0,0.0,0.0]);
    g_words(g,[G_BEGIN,1,g.target,0,2,0,0,0,0,0,G_SET_PIPELINE,post.pipeline,
               G_SET_GROUP,0,post.group,0,G_SET_GROUP,1,post.tables,0,G_DRAW,3,1,0,0,G_END]);
}
