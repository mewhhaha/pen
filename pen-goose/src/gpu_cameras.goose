// Packet projections and offscreen targets shared by native and web cameras.
import asset_data;
import std;
import os;
import math_ext;
import packets;
import protocol;
import scene_data;
import gpu;
import gpu_wire;
import gpu_post;
import gpu_opaque;
import gpu_pyramid;
import gpu_velocity;
import gpu_ray;
import gpu_oit;
import gpu_outdoors;
import gpu_outline;
import gpu_decals;
import gpu_depth;
import gpu_temporal;

// Only view-dependent targets and history move with the camera. All views
// use the same resident meshes, materials, field contents and pipelines.
struct CameraState {
    // Texture dependency index, or -1 minus the split viewport index.
    key: i64 = 0,
    buffers: u32[2] = [0;2],
    views: u32[2] = [0;2],
    front: i64 = 0,
    width: u32 = 0,
    height: u32 = 0,
    target: u32 = 0,
    scene_w: u32 = 0,
    scene_h: u32 = 0,
    post_w: u32 = 0,
    post_h: u32 = 0,
    reversed_z: bool = false,
    color: u32 = 0,
    resolved: u32 = 0,
    depth: u32 = 0,
    contact: DepthMaps = DepthMaps {},
    multisample: u32 = 0,
    samples: u32 = 0,
    temporal: TemporalView = TemporalView {},
    post: GpuPost = GpuPost {},
    opaque: OpaqueScene = OpaqueScene {},
    pyramid: DepthPyramid = DepthPyramid {},
    velocity: VelocityPass = VelocityPass {},
    tracing: RayLighting = RayLighting {},
    oit: OitTargets = OitTargets {},
    outdoors: OutdoorScene = OutdoorScene {},
    outline: OutlinePass = OutlinePass {},
    inspection: OutlinePass = OutlinePass {},
    decals: DecalLayer = DecalLayer {},
    pbr_decals: DecalLayer = DecalLayer {},
}

fn camera_swap<T>(a: T&, b: T&) {
    let old = a;
    a = b;
    b = old;
}

struct ScreenView {
    camera: i64,
    x: u32,
    y: u32,
    width: u32,
    height: u32,
    image: u32 = 0,
}

fn camera_edge(position: f32, extent: u32) -> u32 {
    let edge = position*(extent as f32);
    return clamp_f64((edge as f64)+0.5,0.0,extent as f64) as! u32;
}

fn camera_rectangles(g: const GpuFrame&, p: const f32[:], lay: const PacketLayout&, views: ScreenView[>..]&) -> bool {
    for i in lay.cameras_count {
        let c = lay.cameras_start+i*CAMERA_TARGET_FLOATS;
        if p[c+LANE_CAMERA_TARGET_SPLIT_SCREEN] == 0.0 { continue; }
        let x = p[c+LANE_CAMERA_TARGET_VIEWPORT_X];
        let y = p[c+LANE_CAMERA_TARGET_VIEWPORT_Y];
        let x0 = camera_edge(x,g.width);
        let y0 = camera_edge(y,g.height);
        let x1 = camera_edge(x+p[c+LANE_CAMERA_TARGET_VIEWPORT_W],g.width);
        let y1 = camera_edge(y+p[c+LANE_CAMERA_TARGET_VIEWPORT_H],g.height);
        if x1 <= x0 || y1 <= y0 {
            write_stderr("split-screen viewport produces an empty pixel rectangle\n");
            return false;
        }
        views.push(ScreenView {camera:c,x:x0,y:y0,width:x1-x0,height:y1-y0});
    }
    return true;
}

fn camera_right_handed(v: const f32[:]) -> bool {
    let det = v[0]*(v[5]*v[10]-v[6]*v[9])-v[4]*(v[1]*v[10]-v[2]*v[9])+v[8]*(v[1]*v[6]-v[2]*v[5]);
    if det > 0.000001 { return true; }
    write_stderr(str("render_camera_to_texture requires a right-handed view (det > 0, got ",det,")\n"));
    return false;
}

fn camera_dimension(value: f32) -> u32 {
    if value == 0.0 { return 256; }
    return max(16 as u32,value as! u32);
}

fn camera_release(g: GpuFrame&, view: CameraState&, i: i64) {
    if view.buffers[i] == 0 { return; }
    if view.views[i] != view.buffers[i] {
        g_words(g,[G_DROP,view.views[i]]);
        g.unused_ids.push(view.views[i]);
    }
    g_words(g,[G_DROP,view.buffers[i]]);
    g.unused_ids.push(view.buffers[i]);
    view.buffers[i] = 0;
    view.views[i] = 0;
}

// A material can show its own camera. Keep the previously completed
// image available to all draws until the new view has been submitted.
fn camera_output(g: GpuFrame&, view: CameraState&, w: u32, h: u32, resized: bool) {
    let next = if view.key < 0 { 0 } else { 1-view.front };
    if resized {
        camera_release(g,view,next);
        view.width = w;
        view.height = h;
        view.temporal.valid = false;
        view.temporal.accumulated = false;
        view.post.meter.reset = true;
    }
    if view.buffers[next] == 0 {
        let srgb = view.key >= 0 && g.drawing == G_RGBA8;
        let format = if srgb { g.drawing|G_SRGB_VIEW } else { g.drawing };
        let image = g_texture(g,w,h,format,G_TEX_READ|G_TEX_DRAW|G_TEX_UPLOAD|G_TEX_SAMPLE);
        view.buffers[next] = image;
        view.views[next] = image;
        if srgb {
            view.views[next] = g_id(g);
            g_words(g,[G_VIEW,view.views[next],image,G_SRGBA8,G_D2,1,0,1,0,1]);
        }
    }
    view.target = view.buffers[next];
    view.front = next;
}

fn camera_matrices(out: f32[:], p: const f32[:], c: i64) {
    copy_lanes(out,HDR_VIEW,p[c+LANE_CAMERA_TARGET_VIEW..c+LANE_CAMERA_TARGET_VIEW+16]);
    copy_lanes(out,HDR_PROJECTION,p[c+LANE_CAMERA_TARGET_PROJECTION..c+LANE_CAMERA_TARGET_PROJECTION+16]);
}

fn camera_packet(p: const f32[:], lay: const PacketLayout&, split: bool,
                 out: f32[>..]&, sub: PacketLayout&) {
    sub = lay;
    sub.sprites_count = 0;
    sub.inset_draws_count = 0;
    sub.insets_count = 0;
    sub.cameras_count = 0;
    sub.extensions_count = 0;
    out.clear();
    out.append(p[..lay.extras_end]);
    out[HDR_CAMERA_TARGET_COUNT] = 0.0;
    // Secondary cameras see the world. The primary composition owns
    // HUDs and screen overlays. No view recursively creates more views.
    if lay.extensions_count == 0 { return; }
    var at = lay.extras_end+2;
    out.append(p[lay.extras_end..at]);
    for _ in lay.extensions_count {
        let tag = p[at] as! i64;
        let end = at+2+(p[at+1] as! i64);
        if tag == 65011 || (split && ((tag >= 65001 && tag <= 65003) ||
                                       (tag >= 65005 && tag <= 65007) || tag == 65010)) {
            out.append(p[at..end]);
            sub.extensions_count += 1;
        }
        at = end;
    }
    out[lay.extras_end+1] = sub.extensions_count as f32;
}
