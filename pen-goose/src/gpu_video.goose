// Share Pen's WebGPU converter and expose its result through the same
// texture key as ordinary material images. No RGBA staging on the CPU.
import std;
import os;
import gpu;
import gpu_wire;
import video;
import asset_data;
import packets;
import protocol;
import text_util;

fn video_bind(g: GpuFrame&, v: VideoStream&) {
    if g.video.layout == 0 {
        let layout = g_id(g);
        g_words(g,[G_LAYOUT,layout,5,0,G_FS,G_BIND_IMAGE,G_D2,0,
                   1,G_FS,G_BIND_IMAGE,G_D2,0,2,G_FS,G_BIND_IMAGE,G_D2,0,
                   3,G_FS,G_BIND_SAMPLER,0,0,4,G_FS,G_BIND_UNIFORM,0,0]);
        let shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/yuv420_to_rgba.wgsl"));
        let pipeline = g_id(g);
        g_words(g,[G_PIPELINE,pipeline,shader]);
        g_blob(g,"vs_main");
        g_words(g,[shader]);
        g_blob(g,"fs_main");
        g_words(g,[1,layout,0,4,G_CULL_NONE,1,1,0,1,G_RGBA8,G_REPLACE,15,G_DROP,shader]);
        g.video.layout = layout;
        g.video.pipeline = pipeline;
    }
    let w = v.width as u32;
    let h = v.height as u32;
    for i in 3 {
        let d: u32 = if i == 0 { 1 } else { 2 };
        v.planes[i] = g_texture(g,w/d,h/d,G_R8,G_TEX_UPLOAD|G_TEX_SAMPLE);
    }
    v.params = g_buffer(g,16,G_BUF_UNIFORM);
    g_words(g,[G_UPLOAD,v.params,0,16,v.range,v.siting]);
    g_floats(g,[if v.siting > 0 { 0.5/w as f32 } else { 0.0 },
                if v.siting > 1 { 0.5/h as f32 } else { 0.0 }]);
    v.group = g_bind_group(g,g.video.layout,[v.planes[0],v.planes[1],v.planes[2],g.linear,v.params]);
    v.output = g_texture(g,w,h,G_RGBA8|G_SRGB_VIEW,G_TEX_DRAW|G_TEX_SAMPLE);
    v.view = g_id(g);
    g_words(g,[G_VIEW,v.view,v.output,G_SRGBA8,G_D2,1,0,1,0,1]);
    g.images[v.key] = GpuImage {color:v.view,data:v.output};
}

fn video_upload<Flush>(g: GpuFrame&, v: const VideoStream&) {
    var at = v.start+g.video_offsets[v.first+v.shown] as i64;
    for plane,i in v.planes {
        let d: i64 = if i == 0 { 1 } else { 2 };
        let w = v.width/d;
        let h = v.height/d;
        var y: i64 = 0;
        while y < h {
            let rows = min(G_CHUNK/w,h-y);
            g_words(g,[G_TEXELS,plane,0,0,0,y as u32,w as u32,rows as u32,w as u32]);
            g_blob(g,g.video_bytes[at..at+w*rows]);
            at += w*rows;
            y += rows;
            if g.bytes.len >= G_CHUNK { Flush(g); }
        }
    }
    g_fullscreen(g,v.output,g.video.pipeline,v.group);
}

fn video_load(g: GpuFrame&, v: VideoStream&, dir: const u8[:], assets: const AssetStore&) -> bool {
    let span = assets.dependencies[v.key];
    let name = assets.dependency_names[span.start..span.start+span.len];
    let budget = min(32*1024*1024,64*1024*1024-g.video_bytes.len);
    let at = g.video_bytes.len;
    let first = g.video_offsets.len;
    var candidate = VideoStream {key:v.key,start:at,last_used:g.video.tick};
    if safe_relative(name) && budget > 0 &&
       read_file(str(dir,"/",name),0,budget+1,g.video_bytes) > 0 && g.video_bytes.len-at <= budget &&
       video_index(candidate,g.video_bytes[at..],g.video_offsets) {
        v = candidate;
        return true;
    }
    g.video_bytes.resize(at,0);
    g.video_offsets.resize(first,0);
    v.attempts += 1;
    v.retry = g.video.tick+min(600,60 << min(v.attempts,4));
    write_stderr(str("video stream ",name,": unavailable, invalid Y4M or over budget\n"));
    return false;
}

fn video_forget(g: GpuFrame&, index: i64) {
    let v = g.video_streams[index];
    g.video_streams.swap_remove(index);
    if v.count == 0 { return; }
    for id in [v.view,v.output,v.group,v.params,v.planes[0],v.planes[1],v.planes[2]] {
        g_words(g,[G_DROP,id]);
        g.unused_ids.push(id);
    }
    g.images[v.key] = GpuImage {};
    // The pools are append-only between evictions. Move survivors toward
    // the front in ascending address order, including overlapping ranges.
    for i in v.start..g.video_bytes.len-v.length { g.video_bytes[i] = g.video_bytes[i+v.length]; }
    for i in v.first..g.video_offsets.len-v.count { g.video_offsets[i] = g.video_offsets[i+v.count]; }
    g.video_bytes.resize(g.video_bytes.len-v.length,0);
    g.video_offsets.resize(g.video_offsets.len-v.count,0);
    for &other in g.video_streams {
        if other.start > v.start { other.start -= v.length; other.first -= v.count; }
    }
}

fn video_rebind(g: GpuFrame&, assets: const AssetStore&, key: i64) {
    for mat,i in assets.materials {
        if mat.texture_id == key && g.sprite_groups[i] != 0 {
            let id = g.sprite_groups[i];
            g_words(g,[G_DROP,id]);
            g.unused_ids.push(id);
            g.sprite_groups[i] = 0;
        }
    }
}

fn video_update<Flush>(g: GpuFrame&, dir: const u8[:], assets: const AssetStore&,
                        p: const f32[:], lay: const PacketLayout&) -> bool {
    let count = p[HDR_VIDEO_STREAM_COUNT] as i64;
    if count == 0 && g.video_streams.len == 0 { return false; }
    g.video.tick += 1;
    var changed = false;
    var seen: i64[>..] = [];
    // Resolve from the end so aliases receive exactly one upload per tick.
    for i in count {
        let at = lay.extras_start-(i+1)*VIDEO_STREAM_FLOATS;
        let mat = p[at+LANE_VIDEO_STREAM_MATERIAL] as i64;
        if mat < 0 || mat >= assets.materials.len { continue; }
        let key = assets.materials[mat].texture_id;
        if key < 0 || key >= g.images.len || contains(seen,key) { continue; }
        seen.push(key);
        var index = g.video_streams.len;
        for old,j in g.video_streams { if old.key == key { index = j; break; } }
        if index == g.video_streams.len { g.video_streams.push(VideoStream {key:key}); }
        var v = g.video_streams[index];
        v.last_used = g.video.tick;
        if v.count == 0 && v.attempts < 8 && v.retry <= g.video.tick {
            if video_load(g,v,dir,assets) {
                video_bind(g,v);
                video_rebind(g,assets,key);
                changed = true;
            }
        }
        if v.count > 0 {
            let frame = video_seek(v,p[at+LANE_VIDEO_STREAM_TIME],p[at+LANE_VIDEO_STREAM_SPEED],
                                   p[at+LANE_VIDEO_STREAM_LOOPING] != 0.0);
            if frame != v.shown {
                v.shown = frame;
                video_upload<Flush>(g,v);
            }
        }
        g.video_streams[index] = v;
    }
    var i = g.video_streams.len;
    while i > 0 {
        i -= 1;
        if g.video.tick-g.video_streams[i].last_used >= 180 {
            video_rebind(g,assets,g.video_streams[i].key);
            video_forget(g,i);
            changed = true;
        }
    }
    return changed;
}
