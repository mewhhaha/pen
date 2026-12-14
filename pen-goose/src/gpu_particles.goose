// An emitter's clock selects its living births. Simulation is closed form,
// so a seek, a replay and a direct render all place the same particles.
import std;
import math;
import packets;
import asset_data;
import protocol;
import math_ext;
import scene_data;
import gpu;
import gpu_wire;

struct TrailDraw {
    ribbon: bool, additive: bool, image: u32, first: u32, count: u32,
}

struct ParticlePass {
    layouts: u32[2] = [0;2],
    pipelines: u32[4] = [0;4],
    view: u32 = 0, ribbon_view: u32 = 0, dot: u32 = 0,
    simulate: u32 = 0, sim_group: u32 = 0, sim_layout: u32 = 0,
    params: u32 = 0, particles: u32 = 0, strips: u32 = 0,
    param_bytes: i64 = 0, particle_bytes: i64 = 0, strip_bytes: i64 = 0,
    vertices: i64 = 0,
    groups: u32[>..] = [],
}

fn particle_init(g: GpuFrame&, fx: ParticlePass&) {
    fx.sim_layout = g_id(g);
    fx.sim_group = g_id(g);
    fx.params = g_id(g);
    fx.particles = g_id(g);
    g_words(g,[G_LAYOUT,fx.sim_layout,2,0,G_CS,G_BIND_STORAGE,0,0,1,G_CS,G_BIND_MUTABLE,0,0]);
    let shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/particles.wgsl"));
    fx.simulate = g_compute(g,shader,"simulate",[fx.sim_layout]);
    var pixels: u8[>..] = [];
    for y in 64 {
        for x in 64 {
            let u = (x as f64 + 0.5)/32.0-1.0;
            let v = (y as f64 + 0.5)/32.0-1.0;
            let alpha = 1.0-min_f64(1.0,u*u+v*v);
            pixels.append([255,255,255,(255.0*alpha*alpha+0.5) as! u8]);
        }
    }
    fx.dot = g_id(g);
    g_words(g,[G_TEXTURE,fx.dot,64,64,1,7,1,G_SRGBA8,G_TEX_SAMPLE|G_TEX_DRAW|G_TEX_UPLOAD,G_D2]);
    g_texels(g,fx.dot,0,64,64,256,pixels);
    g_image_mips(g,fx.dot,G_SRGBA8,7);
}

fn trail_tint(material: const MaterialRec&) -> f32[4] {
    return [material.r as! f32,material.g as! f32,material.b as! f32,material.a as! f32];
}

fn emit_particles<Flush>(g: GpuFrame&, fx: ParticlePass&, draws: TrailDraw[>..]&, dir: const u8[:], assets: const AssetStore&,
                         p: const f32[:], lay: const PacketLayout&) {
    var params: u8[>..] = [];
    var total: i64 = 0;
    for i in lay.emitters_count {
        let start = lay.emitters_start+i*EMITTER_FLOATS;
        let e = p[start..start+EMITTER_FLOATS];
        let mat = assets.materials[e[LANE_EMITTER_MATERIAL] as i64];
        if !mat.loaded { continue; }
        let time = e[LANE_EMITTER_TIME] as f64;
        let rate = e[LANE_EMITTER_RATE] as f64;
        let life = e[LANE_EMITTER_LIFETIME] as f64;
        if rate <= 0.0 || life <= 0.0 || time < 0.0 { continue; }
        let slots = min_f64(ceil(life*rate)+1.0,MAX_PARTICLES as f64);
        if total+(slots as i64) > 2097152 { break; }
        var last = floor(time*rate);
        if e[LANE_EMITTER_DURATION] > 0.0 { last = min_f64(last,ceil((e[LANE_EMITTER_DURATION] as f64)*rate)-1.0); }
        let first = max_f64(max_f64(-1.0,floor((time-life)*rate))+1.0,last-slots+1.0);
        let alive = clamp_f64(last-first+1.0,0.0,slots);
        if fx.simulate == 0 { particle_init(g,fx); }
        let image = g_image<Flush>(g,dir,assets,mat.texture_id,false,fx.dot);
        let tint = trail_tint(mat);
        // Keep counts and seeds as integer words, including wrapped birth ids.
        var data: f32[44] = [0.0;44];
        copy_lanes(data,0,e[LANE_EMITTER_TRANSFORM..LANE_EMITTER_TRANSFORM+16]);
        copy_lanes(data,16,e[LANE_EMITTER_VELOCITY..LANE_EMITTER_DRAG+1]);
        for j in 8 { data[24+j] = e[LANE_EMITTER_COLOR_START+j]*tint[j%4]; }
        copy_lanes(data,32,[e[LANE_EMITTER_RADIUS],e[LANE_EMITTER_SIZE_START],e[LANE_EMITTER_SIZE_END],e[LANE_EMITTER_LIFETIME],
                            (time-first/rate) as! f32,(1.0/rate) as! f32,e[LANE_EMITTER_FLIPBOOK_FPS],0.0,
                            e[LANE_EMITTER_SOFT_DEPTH],min(e[LANE_EMITTER_LIT],1.0),
                            max(e[LANE_EMITTER_FLIPBOOK_COLS],1.0),max(e[LANE_EMITTER_FLIPBOOK_ROWS],1.0)]);
        let birth = first-floor(first/4294967296.0)*4294967296.0;
        let words: u32[8] = [total as u32,slots as! u32,alive as! u32,birth as! u32,e[LANE_EMITTER_SEED] as! u32,0,0,0];
        params.append(bytes_of(data[..]));
        params.append(bytes_of(words[..]));
        draws.push(TrailDraw {false,e[LANE_EMITTER_ADDITIVE] > 0.0,image,total as u32,slots as! u32});
        total += slots as i64;
    }
    if total == 0 { return; }
    g_grow_buffer(g,fx.params,fx.param_bytes,params.len,G_BUF_STORAGE);
    g_grow_buffer(g,fx.particles,fx.particle_bytes,total*48,G_BUF_STORAGE);
    g_upload(g,fx.params,0,params);
    // arrayLength in the shader must exclude spare capacity after shrinking.
    g_words(g,[G_GROUP,fx.sim_group,fx.sim_layout,2,0,fx.params,0,params.len as u32,1,fx.particles,0,(total*48) as u32,
               G_DISPATCH,fx.simulate,1,fx.sim_group,((total+63)/64) as u32,1,1]);
}

struct RibbonVec { x: f32, y: f32, z: f32 }

fn ribbon_position(points: const f32[:], index: i64) -> RibbonVec {
    let at = index*RIBBON_FLOATS+LANE_RIBBON_POSITION;
    return RibbonVec {points[at],points[at+1],points[at+2]};
}

fn ribbon_sub(a: RibbonVec, b: RibbonVec) -> RibbonVec { return RibbonVec {a.x-b.x,a.y-b.y,a.z-b.z}; }
fn ribbon_length(v: RibbonVec) -> f32 { return sqrt(v.x*v.x+v.y*v.y+v.z*v.z); }
fn ribbon_unit(v: RibbonVec, fallback: RibbonVec) -> RibbonVec {
    let len = ribbon_length(v);
    if len > 0.000001 && len <= 3.4028234e38 { return RibbonVec {v.x/len,v.y/len,v.z/len}; }
    return fallback;
}

fn ribbon_strip(points: const f32[:], eye: RibbonVec, mat: const MaterialRec&, vertices: f32[>..]&) {
    let tint = trail_tint(mat);
    let count = points.len/RIBBON_FLOATS;
    var total: f32 = 0.0;
    for i in 1..count {
        total += ribbon_length(ribbon_sub(ribbon_position(points,i),ribbon_position(points,i-1)));
    }
    let scale: f32 = if total > 0.000001 { 1.0/total } else { 0.0 };
    var distance: f32 = 0.0;
    var prior: f32[20] = [0.0;20];
    for i in count {
        let p = ribbon_position(points,i);
        let before = ribbon_position(points,max(i-1,0));
        let after = ribbon_position(points,min(i+1,count-1));
        distance += ribbon_length(ribbon_sub(p,before));
        let t = ribbon_unit(ribbon_sub(after,before),RibbonVec {0.0,0.0,-1.0});
        let v = ribbon_unit(ribbon_sub(eye,p),RibbonVec {0.0,1.0,0.0});
        let axis = ribbon_unit(RibbonVec {t.y*v.z-t.z*v.y,t.z*v.x-t.x*v.z,t.x*v.y-t.y*v.x},RibbonVec {1.0,0.0,0.0});
        let base = i*RIBBON_FLOATS;
        let width = points[base+LANE_RIBBON_WIDTH]*0.5;
        var edge: f32[20] = [0.0;20];
        for k in 2 {
            let w = if k == 0 { -width } else { width };
            let at = k*10;
            copy_lanes(edge,at,[p.x+axis.x*w,p.y+axis.y*w,p.z+axis.z*w,distance*scale,k as f32]);
            for j in 4 { edge[at+5+j] = points[base+LANE_RIBBON_COLOR+j]*tint[j]; }
            edge[at+9] = points[base+LANE_RIBBON_SOFT_DEPTH];
        }
        if i > 0 {
            vertices.append(prior[..]);
            vertices.append(edge[10..]);
            vertices.append(prior[..10]);
            vertices.append(edge[10..]);
            vertices.append(edge[..10]);
        }
        prior = edge;
    }
}

fn emit_ribbons<Flush>(g: GpuFrame&, fx: ParticlePass&, draws: TrailDraw[>..]&, dir: const u8[:], assets: const AssetStore&,
                       p: const f32[:], lay: const PacketLayout&) {
    let view = mat4_from_f32(p,HDR_VIEW);
    let camera = mat4_inverse(view);
    let eye = RibbonVec {camera.m[12] as! f32,camera.m[13] as! f32,camera.m[14] as! f32};
    var vertices: f32[>..] = [];
    var at = lay.ribbons_start;
    let end = at+lay.ribbons_count*RIBBON_FLOATS;
    while at < end {
        let start = at;
        at += RIBBON_FLOATS;
        // Only adjacent points with the same id, material and blend mode join.
        while at < end && p[at..at+3] == p[start..start+3] { at += RIBBON_FLOATS; }
        if at-start < 2*RIBBON_FLOATS { continue; }
        let mat = assets.materials[p[start+LANE_RIBBON_MATERIAL] as i64];
        if !mat.loaded { continue; }
        let image = g_image<Flush>(g,dir,assets,mat.texture_id,false,g.white);
        let first = vertices.len/10;
        ribbon_strip(p[start..at],eye,mat,vertices);
        draws.push(TrailDraw {true,p[start+LANE_RIBBON_ADDITIVE] > 0.0,image,first as u32,(vertices.len/10-first) as u32});
    }
    fx.vertices = vertices.len/10;
    if vertices.len == 0 { return; }
    if fx.strips == 0 { fx.strips = g_id(g); }
    g_grow_buffer(g,fx.strips,fx.strip_bytes,vertices.len*4,G_BUF_VERTEX);
    g_upload(g,fx.strips,0,bytes_of(vertices[..]));
}

fn trail_shader(g: GpuFrame&, source: const u8[:], additive: bool) -> u32 {
    let marker = "${translucency}";
    let blend = "${additive}";
    let a = find(source,marker);
    let b = find(source,blend);
    var code: u8[>..] = [];
    code.append(source[..a]);
    code.append(embed_file("../../crates/pen-render/src/shaders/translucency.wgsl"));
    code.append(source[a+marker.len..b]);
    code.append(if additive { "true" } else { "false" });
    code.append(source[b+blend.len..]);
    return g_shader(g,code);
}

fn trail_pipeline(g: GpuFrame&, fx: ParticlePass&, kind: i64, additive: bool, samples: u32) {
    let slot = 2*kind+(if additive { 1 } else { 0 });
    if fx.pipelines[slot] != 0 { return; }
    if fx.layouts[kind] == 0 {
        fx.layouts[kind] = g_id(g);
        let all = G_VS|G_FS;
        g_words(g,[G_LAYOUT,fx.layouts[kind],(8-kind) as u32,0,all,G_BIND_UNIFORM,0,0]);
        if kind == 0 {
            g_words(g,[1,G_VS,G_BIND_STORAGE,0,0,2,G_FS,G_BIND_IMAGE,G_D2,0,3,G_FS,G_BIND_SAMPLER,0,0]);
        } else {
            g_words(g,[1,G_FS,G_BIND_IMAGE,G_D2,0,2,G_FS,G_BIND_SAMPLER,0,0]);
        }
        g_words(g,[6,all,G_BIND_SAMPLER,0,0,15,G_FS,G_BIND_FLOAT,G_D2,0,
                   16,all,G_BIND_IMAGE,G_D3,0,17,all,G_BIND_UNIFORM,0,0]);
    }
    var shader: u32 = 0;
    if kind == 0 { shader = trail_shader(g,embed_file("../../crates/pen-render/src/shaders/particle_quads.wgsl"),additive); }
    else { shader = trail_shader(g,embed_file("../../crates/pen-render/src/shaders/ribbons.wgsl"),additive); }
    let id = g_id(g);
    fx.pipelines[slot] = id;
    g_words(g,[G_PIPELINE,id,shader]); g_blob(g,"vertex");
    g_words(g,[shader]); g_blob(g,"fragment");
    g_words(g,[1,fx.layouts[kind]]);
    if kind == 0 { g_words(g,[0]); }
    else { g_words(g,[1,1,40,4,G_FLOAT3,0,0,G_FLOAT2,12,1,G_FLOAT4,20,2,G_FLOAT,36,3]); }
    // Preserve scene alpha for the post-processing passes.
    let mode = if additive { G_ADD } else { G_PREMULTIPLIED };
    g_words(g,[4,G_CULL_NONE,1,samples,G_DEPTH_STENCIL,g_nearer(g),0,0,0,0,1,G_RGBA16F,mode,7,G_DROP,shader]);
    g.unused_ids.push(shader);
}

fn particle_prepare<Flush>(g: GpuFrame&, fx: ParticlePass&, draws: TrailDraw[>..]&, dir: const u8[:], assets: const AssetStore&,
                           p: const f32[:], active: const f32[:], lay: const PacketLayout&, samples: u32) {
    fx.vertices = 0;
    if lay.emitters_count > 0 { emit_particles<Flush>(g,fx,draws,dir,assets,p,lay); }
    if lay.ribbons_count > 0 { emit_ribbons<Flush>(g,fx,draws,dir,assets,p,lay); }
    if draws.len == 0 { return; }
    if fx.view == 0 { fx.view = g_buffer(g,224,G_BUF_UNIFORM); }
    let proj = mat4_from_f32(p,HDR_PROJECTION);
    let view = mat4_from_f32(p,HDR_VIEW);
    var data: f32[56] = [0.0;56];
    let vp = mat4_mul(proj,view);
    let inverse = mat4_inverse(proj);
    write_matrix(data,0,vp);
    write_matrix(data,16,inverse);
    for i in 3 {
        data[32+i] = p[HDR_VIEW+4*i];
        data[36+i] = p[HDR_VIEW+4*i+1];
        data[40+i] = p[HDR_LIGHT_DIRECTION+i];
        data[44+i] = p[HDR_LIGHT_COLOR+i];
        data[48+i] = p[HDR_AMBIENT+i];
    }
    data[52] = 1.0; data[53] = 1.0;
    g_upload(g,fx.view,0,bytes_of(data[..]));
    // Billboards use the authored projection. Ribbons follow the same
    // jittered projection as solid geometry during temporal accumulation.
    if fx.vertices > 0 {
        if fx.ribbon_view == 0 { fx.ribbon_view = g_buffer(g,128,G_BUF_UNIFORM); }
        let projection = mat4_from_f32(active,HDR_PROJECTION);
        let clipped = mat4_mul(projection,view);
        let inv = mat4_inverse(projection);
        write_matrix(data,0,clipped);
        write_matrix(data,16,inv);
        g_upload(g,fx.ribbon_view,0,bytes_of(data[..32]));
    }
    for i in draws.len {
        let draw = draws[i];
        trail_pipeline(g,fx,if draw.ribbon { 1 } else { 0 },draw.additive,samples);
        if i >= fx.groups.len { fx.groups.push(g_id(g)); }
    }
}

fn particle_bind(g: GpuFrame&, fx: const ParticlePass&, draws: const TrailDraw[:], depth: u32, volume: u32, fog: u32) {
    for draw,i in draws {
        if draw.ribbon {
            g_words(g,[G_GROUP,fx.groups[i],fx.layouts[1],7,0,fx.ribbon_view,0,128,1,draw.image,0,0,2,g.linear,0,0]);
        } else {
            g_words(g,[G_GROUP,fx.groups[i],fx.layouts[0],8,0,fx.view,0,224,1,fx.particles,0,0,
                       2,draw.image,0,0,3,g.linear,0,0]);
        }
        g_words(g,[6,g.linear,0,0,15,depth,0,0,16,volume,0,0,17,fog,0,0]);
    }
}

fn particle_draw(g: GpuFrame&, fx: const ParticlePass&, draws: const TrailDraw[:]) {
    if fx.vertices > 0 { g_words(g,[G_VERTEX,0,fx.strips,0,(fx.vertices*40) as u32]); }
    for draw,i in draws {
        let slot = (if draw.ribbon { 2 } else { 0 })+(if draw.additive { 1 } else { 0 });
        g_words(g,[G_SET_PIPELINE,fx.pipelines[slot],G_SET_GROUP,0,fx.groups[i],0]);
        if draw.ribbon { g_words(g,[G_DRAW,draw.count,1,draw.first,0]); }
        else { g_words(g,[G_DRAW,6,draw.count,0,draw.first]); }
    }
}
