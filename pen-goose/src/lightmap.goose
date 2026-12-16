// Static lighting has no game session. The same headless WebGPU device
// consumes the scene buffers, compute passes and image readbacks.
import std;
import os;
import math;
import binary;
import assets;
import launcher;
import window_wire;
import gpu;
import gpu_wire;
import gpu_ray;
import ray_scene;
import lightmap_job;
import lightmap_uv;
import png;

fn bake_geometry(g: GpuFrame&, s: BakeScene&, pool: RayPool&) -> bool {
    pool.instances = g_id(g);
    pool.tree = g_id(g);
    pool.geometry = g_buffer(g,s.nodes.len*4,G_BUF_STORAGE);
    pool.triangles = g_buffer(g,s.triangles.len*4,G_BUF_STORAGE);
    pool.tri_count = s.triangles.len/24;
    ray_upload(g,pool.geometry,s.nodes) { frame => g_chunk(frame,true); };
    ray_upload(g,pool.triangles,s.triangles) { frame => g_chunk(frame,true); };
    var nodes: f32[>..] = [];
    var instances: f32[>..] = [];
    return ray_tree(g,pool,s.objects,s.items,nodes,instances) { frame => g_chunk(frame,true); };
}

fn bake_gbuffer(g: GpuFrame&, s: const BakeScene&, images: const u32[:]) {
    let w = s.width;
    let h = s.height;
    let step = min(h,G_CHUNK/(w*16));
    var pos: f32[>..] = [];
    var norm: f32[>..] = [];
    var first: i64 = 0;
    while first < h {
        let n = min(step,h-first);
        pos.resize(n*w*4,0.0);
        norm.resize(n*w*4,0.0);
        bake_strip(s.targets,w,h,first,n,pos,norm);
        for id,i in images {
            if g.bytes.len+16*n*w > G_CHUNK { g_chunk(g,true); }
            g_words(g,[G_TEXELS,id,0,0,0,first as u32,w as u32,n as u32,(w*16) as u32]);
            if i == 0 { g_blob(g,bytes_of(pos[..])); }
            else { g_blob(g,bytes_of(norm[..])); }
        }
        first += n;
    }
}

fn bake_record(g: GpuFrame&, s: BakeScene&, result: u32[:]) -> bool {
    var pool = RayPool {};
    if !bake_geometry(g,s,pool) { return false; }
    let w = s.width as u32;
    let h = s.height as u32;
    let input = G_TEX_SAMPLE|G_TEX_UPLOAD;
    let output = G_TEX_SAMPLE|G_TEX_READ|G_TEX_STORAGE;
    let pos = g_texture(g,w,h,G_RGBA32F,input);
    let normal = g_texture(g,w,h,G_RGBA32F,input);
    bake_gbuffer(g,s,[pos,normal]);
    var other: u32[3] = [0;3];
    for i in 3 {
        result[i] = g_texture(g,w,h,G_RGBA32F,output);
        other[i] = g_texture(g,w,h,G_RGBA32F,output);
    }
    var code: u8[>..] = [];
    code.append(embed_file("../../crates/pen-render/src/shaders/tlas_traversal.wgsl"));
    code.append("\n");
    code.append(embed_file("../../crates/pen-render/src/shaders/lightmap_bake.wgsl"));
    let shader = g_shader(g,code);
    let trace = ray_stage(g,shader,"bake_lightmap",96,[G_BIND_UNIFORM,G_BIND_STORAGE,G_BIND_STORAGE,
                          G_BIND_STORAGE,G_BIND_STORAGE,G_BIND_FLOAT,G_BIND_FLOAT,G_RGBA32F,G_RGBA32F,G_RGBA32F],0);
    g_words(g,[G_UPLOAD,trace.uniform,0,96]);
    g_floats(g,s.sky);
    g_words(g,[pool.node_count as u32,pool.count as u32,pool.tri_count as u32,0xffffffff,w,h,
               min(256,max(1,s.samples)) as u32,min(4,max(1,s.bounces)) as u32]);
    ray_dispatch(g,trace,w,h,[trace.uniform,pool.tree,pool.instances,pool.geometry,pool.triangles,
                             pos,normal,result[0],result[1],result[2]]);
    let clean = ray_stage(g,shader,"denoise_lightmap",0,[G_BIND_FLOAT,G_BIND_FLOAT,G_BIND_FLOAT,G_RGBA32F],0);
    ray_dispatch(g,clean,w,h,[result[0],normal,pos,other[0]]);
    let before = result[0];
    result[0] = other[0];
    other[0] = before;
    let grow = ray_stage(g,shader,"dilate_lightmap",0,[G_BIND_FLOAT,G_RGBA32F],0);
    for _ in min(s.gutter,8) {
        for j in 3 {
            ray_dispatch(g,grow,w,h,[result[j],other[j]]);
            let src = result[j];
            result[j] = other[j];
            other[j] = src;
        }
    }
    return true;
}

// The Pen HDR reader expects uncompressed scanline OpenEXR with A,B,G,R
// float channels. Write the row directory before streaming pixel strips.
fn bake_exr_header(w: i64, h: i64, out: u8[>..]&) {
    binary::write_u32le(out,0x01312f76);
    binary::write_u32le(out,2);
    out.append("channels\0chlist\0");
    binary::write_u32le(out,73);
    for channel in "ABGR" {
        out.push(channel); out.push(0);
        binary::write_u32le(out,2);
        binary::write_u32le(out,0);
        binary::write_u32le(out,1);
        binary::write_u32le(out,1);
    }
    out.push(0);
    out.append("compression\0compression\0");
    binary::write_u32le(out,1);
    out.push(0);
    out.append("dataWindow\0box2i\0");
    binary::write_u32le(out,16);
    binary::write_u64le(out,0);
    binary::write_u32le(out,(w-1) as u32);
    binary::write_u32le(out,(h-1) as u32);
    out.push(0);
    let start = out.len+h*8;
    for y in h { binary::write_u64le(out,(start+y*(8+w*16)) as u64); }
}

fn bake_output(g: GpuFrame&, file: const u8[:], w: i64, h: i64, image: u32, kind: i64) -> bool {
    var raw: u8[>..] = [];
    var data: u8[>..] = [];
    var encoded: u8[>..] = [];
    let channels: i64 = if kind == 2 { 1 } else { 4 };
    var stream = PngStream {};
    if kind == 0 { bake_exr_header(w,h,encoded); }
    else { png_begin(w,h,channels,encoded); }
    if !write_file(file,encoded) { return false; }
    var row: i64 = 0;
    while row < h {
        let n = min(h-row,G_CHUNK/(w*16));
        g_words(g,[G_READ_RGBA32F,image,w as u32,n as u32,row as u32]);
        if !g_read_bytes(g,w*n*16,raw) { return false; }
        data.clear();
        if kind == 0 {
            for y in n {
                binary::write_u32le(data,(row+y) as u32);
                binary::write_u32le(data,(w*16) as u32);
                for k in 4 {
                    for x in w {
                        var v: f32 = 1.0;
                        if k != 0 { v = max(0.0,binary::f32_of_bits(binary::u32le(raw,16*(y*w+x)+4*(3-k)))); }
                        binary::write_f32le(data,v);
                    }
                }
            }
            if !append_file(file,data) { return false; }
        } else {
            for i in n*w {
                for j in channels {
                    let v = binary::f32_of_bits(binary::u32le(raw,16*i+4*j));
                    data.push(bake_round(min(1.0,max(0.0,v))*255.0) as! u8);
                }
            }
            encoded.clear();
            png_rows(stream,w*channels,n,data,row+n == h,encoded);
            if !append_file(file,encoded) { return false; }
        }
        row += n;
    }
    return true;
}

fn bake_manifest(s: const BakeScene&, file: const u8[:], charts: i64, used: f32) -> bool {
    var text = str("{\n  \"width\": ",s.width,", \"height\": ",s.height,
                   ", \"samples\": ",s.samples,", \"bounces\": ",s.bounces,
                   ",\n  \"chart_count\": ",charts,", \"utilization\": ",used,",\n");
    text.append("  \"irradiance\": \"lightmap_irradiance.exr\",\n");
    text.append("  \"directional\": \"lightmap_directional.png\",\n");
    text.append("  \"shadowmask\": \"lightmap_shadowmask.png\",\n  \"triangle_uv2\": [");
    for t,i in s.targets {
        if i > 0 { text.append(","); }
        let v = t.uv;
        text.append(str("\n    [[",v[0],",",v[1],"],[",v[2],",",v[3],"],[",v[4],",",v[5],"]]"));
    }
    text.append("\n  ]\n}\n");
    return write_file(file,text);
}

fn bake_error(message: const u8[:]) -> i64 {
    write_stderr(str("bake-lightmaps: ",message,"\n"));
    return 1;
}

fn bake_command() -> i64 {
    let argv = args();
    var file: u8[>..] = [];
    var dir: u8[>..] = [];
    var side: i64 = -1;
    var samples: i64 = -1;
    var bounces: i64 = -1;
    var i: i64 = 2;
    while i < argv.len {
        let key = argv[i]; i += 1;
        if key == "--help" || key == "-h" {
            print("pen bake-lightmaps FILE [--out DIR] [--size N] [--samples N] [--bounces N]");
            return 0;
        } else if key == "--out" && i < argv.len && dir.len == 0 {
            dir.append(argv[i]); i += 1;
        } else if (key == "--size" || key == "--samples" || key == "--bounces") && i < argv.len {
            let value,ok = parse_int(argv[i]); i += 1;
            if !ok || value < 0 || value > 4294967295 { return bake_error(str("invalid ",key)); }
            if key == "--size" { side = value; }
            if key == "--samples" { samples = value; }
            if key == "--bounces" { bounces = value; }
        } else if starts_with(key,"-") || file.len != 0 { return bake_error(str("unexpected argument ",key)); }
        else { file.append(key); }
    }
    if file.len == 0 { return bake_error("expected a bake job JSON file"); }
    if dir.len == 0 { dir.append("lightmaps"); }
    var marker: u8[>..] = [];
    if !env("PEN_GPU_PIPE",marker) || marker[..] != "1" { return bake_error("requires the --gpu device"); }
    var s = BakeScene {};
    if !bake_load(s,file) { return bake_error("invalid lightmap job or mesh"); }
    if s.targets.len == 0 { return bake_error("no bake_target triangles"); }
    if side >= 0 { s.width = side; s.height = side; }
    if samples >= 0 { s.samples = samples; }
    if bounces >= 0 { s.bounces = bounces; }
    if s.width < 16 || s.height < 16 || s.width > 8192 || s.height > 8192 {
        return bake_error("expected dimensions from 16 to 8192");
    }
    let charts,used = bake_pack(s.targets,s.width,s.height,s.gutter);
    if charts == 0 { return bake_error("cannot pack UV charts in this atlas"); }
    if !ensure_directory(dir) { return bake_error("cannot create output directory"); }
    var g = GpuFrame {};
    var images: u32[3] = [0;3];
    if !bake_record(g,s,images) ||
       !bake_output(g,str(dir,"/lightmap_irradiance.exr"),s.width,s.height,images[0],0) ||
       !bake_output(g,str(dir,"/lightmap_directional.png"),s.width,s.height,images[1],1) ||
       !bake_output(g,str(dir,"/lightmap_shadowmask.png"),s.width,s.height,images[2],2) ||
       !bake_manifest(s,str(dir,"/lightmap_manifest.json"),charts,used) { return bake_error("could not write baked maps"); }
    send_word(0);
    var ack: u8[>..] = [];
    if !read_exact(ack,4) || binary::u32le(ack,0) != 0 { return bake_error("device did not close"); }
    print("Baked ",s.width,"x",s.height," lightmaps (",charts," charts, ",bake_round(used*100.0) as i64,
          "% UV2 utilization, ",s.samples," spp, ",s.bounces," bounces) -> ",dir);
    return 0;
}
