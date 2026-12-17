// An asset preview is a single draw with its own camera, depth buffer,
// exposure and device resources. It never advances the game or tools guest.
import std;
import protocol;
import packets;
import assets;
import asset_data;
import tool_atlas;
import math_ext;
import render;
import retained_scene;
import gpu;
import gpu_scene;
import scene_data;
import window_wire;

fn preview_camera(p: f32[:], store: const AssetStore&, mesh: i64) {
    let m = store.meshes[mesh];
    var bounds = m.bounds;
    if m.instance_count == 0 {
        for i in m.vert_count {
            for j in 3 {
                let v = store.positions[m.pos_start+i*3+j];
                if i == 0 || v < bounds[j] { bounds[j] = v; }
                if i == 0 || v > bounds[j+3] { bounds[j+3] = v; }
            }
        }
    }
    let low = v3(bounds[0],bounds[1],bounds[2]);
    let high = v3(bounds[3],bounds[4],bounds[5]);
    let center = v3_scale(v3_add(high,low),0.5);
    let radius = max_f64(v3_len(v3_sub(high,low))*0.5,0.001);
    let dist = radius*2.6;
    let back = v3_norm(v3(0.9,0.7,1.3));
    let eye = v3_add(center,v3_scale(back,dist));
    let right = v3_norm(v3_cross(v3(0.0,1.0,0.0),back));
    let up = v3_cross(back,right);
    let v = HDR_VIEW;
    for axis,i in [right,up,back] {
        p[v+i] = axis.x as! f32;
        p[v+i+4] = axis.y as! f32;
        p[v+i+8] = axis.z as! f32;
        p[v+i+12] = (-v3_dot(axis,eye)) as! f32;
    }
    p[v+15] = 1.0;
    let z0 = dist-radius*1.5;
    let z1 = dist+radius*1.5;
    let at = HDR_PROJECTION;
    p[at] = 1.5;
    p[at+5] = 2.4;
    p[at+10] = (-z1/(z1-z0)) as! f32;
    p[at+11] = -1.0;
    p[at+14] = (-(z0*z1)/(z1-z0)) as! f32;
}

fn preview_draw<Display>(atlas: ToolAtlas&, slot: i64, mesh: i64, material: i64,
                cat: const Catalog&, dir: const u8[:], store: AssetStore&, device: bool) -> bool {
    if mesh >= cat.meshes.len || material >= cat.materials.len { return true; }
    ensure_mesh_loaded(dir,cat,store,mesh);
    if !store.meshes[mesh].loaded || !store.materials[material].loaded { return false; }
    var p: f32[>..] = [];
    p.resize(PACKET_HEADER_FLOATS+DRAW_FLOATS,0.0);
    p[HDR_MAGIC] = PACKET_MAGIC;
    p[HDR_SCHEMA] = 1.0;
    p[HDR_DRAW_COUNT] = 1.0;
    preview_camera(p,store,mesh);
    copy_lanes(p,HDR_CLEAR,[0.06,0.08,0.11,1.0]);
    copy_lanes(p,HDR_AMBIENT,[0.35,0.36,0.42]);
    copy_lanes(p,HDR_LIGHT_DIRECTION,[-0.45,-0.8,-0.4]);
    copy_lanes(p,HDR_LIGHT_COLOR,[1.0,0.97,0.92]);
    p[HDR_FOG_HEIGHT] = 1.0;
    p[HDR_FOG_NOISE_SCALE] = 1.0;
    p[HDR_QUALITY_MSAA] = 1.0;
    p[HDR_QUALITY_SCALE] = 1.0;
    p[HDR_QUALITY_FILTERING] = 1.0;
    copy_lanes(p,HDR_EXPOSURE_MIN,[-6.0,6.0,3.0,1.0,0.1,0.9,0.0,-10.0,6.0,0.18]);
    copy_lanes(p,HDR_GRADE_CONTRAST,[1.0,0.18,1.0]);
    copy_lanes(p,HDR_GRADE_GAMMA,[1.0,1.0,1.0,1.0,1.0,1.0]);
    p[HDR_GRADE_LUT_WEIGHT] = 1.0;
    p[HDR_GRADE_VIGNETTE_RADIUS] = 0.5;
    p[HDR_MOTION_BLUR_MAX_RADIUS] = 0.05;
    p[HDR_MOTION_BLUR_SAMPLES] = 8.0;
    p[HDR_DOF_MAX_BLUR] = 0.025;
    p[PACKET_HEADER_FLOATS+LANE_DRAW_MESH] = mesh as f32;
    p[PACKET_HEADER_FLOATS+LANE_DRAW_MATERIAL] = material as f32;
    for i in 4 { p[PACKET_HEADER_FLOATS+LANE_DRAW_TRANSFORM+i*5] = 1.0; }
    var why: u8[>..] = [];
    let layout = validate_render_packet(p,1,cat,why);
    if !layout.valid { return false; }
    var scene = RetainedScene {};
    var image = Framebuffer {};
    let w = 2*SLOT_W;
    let h = 2*SLOT_H;
    if device {
        var g = GpuFrame { preview: true, width: w as u32, height: h as u32 };
        var s = GpuScene {};
        s.fields.resize(cat.materials.len,FieldImage {});
        mesh_updates(s,p,layout,0.0);
        var events: EventRecord[>..] = [];
        if !Display(WINDOW_GPU,events,image.rgba,cat,p,layout,dir,g,s,store,scene) { return false; }
    } else {
        fb_init(image,w,h);
        render_packet(image,p,layout,store,scene);
    }
    atlas_put(atlas,slot,image.rgba,w,h);
    return true;
}

fn draw_previews<Display>(atlas: ToolAtlas&, cat: const Catalog&, dir: const u8[:],
                 store: AssetStore&, device: bool) -> bool {
    if !atlas_open(atlas,dir,store) { return true; }
    var ok = true;
    for i in atlas.previews.len {
        let p = atlas.previews[i];
        if p.drawn { continue; }
        let mesh = if p.kind == DEVTOOLS_ASSET_MESH { p.index } else { p.other };
        let mat = if p.kind == DEVTOOLS_ASSET_MESH { p.other } else { p.index };
        if preview_draw<Display>(atlas,p.slot,mesh,mat,cat,dir,store,device) {
            atlas.previews[i].drawn = true;
        } else { ok = false; }
    }
    return ok;
}
