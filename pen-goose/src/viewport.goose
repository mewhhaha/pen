// The inspector belongs to the checkout session. Only draw indices and
// pointer coordinates survive a frame, never a view of a guest packet.
import std;
import os;
import math;
import math_ext;
import protocol;
import packets;

struct Viewport {
    enabled: bool = false, showing: bool = false,
    outlines: bool = true, gizmos: bool = true, bounds: bool = true, hud: bool = true,
    hovered: i64 = -1, selected: i64 = -1,
    x: f32 = 0.0, y: f32 = 0.0,
    pending: bool = false, click_x: f32 = 0.0, click_y: f32 = 0.0,
    calls: i64 = 0,
}

fn viewport_status(label: const u8[:], enabled: bool) {
    write_stderr(str("Viewport ",label,if enabled { " on\n" } else { " off\n" }));
}

fn viewport_command(v: Viewport&, line: const u8[:]) -> bool {
    var start: i64 = 0;
    var end = line.len;
    while start < end && is_space(line[start]) { start += 1; }
    while end > start && is_space(line[end-1]) { end -= 1; }
    if end-start < 9 || line[start..start+9] != "/viewport" { return false; }
    start += 9;
    if start < end && !is_space(line[start]) { return false; }
    while start < end && is_space(line[start]) { start += 1; }
    let action = line[start..end];
    if action == "on" || action == "off" || action == "toggle" {
        v.enabled = if action == "toggle" { !v.enabled } else { action == "on" };
        if !v.enabled { v.pending = false; }
        viewport_status("overlay",v.enabled);
    } else if action == "outlines" {
        v.outlines = !v.outlines;
        viewport_status("outlines",v.outlines);
    } else if action == "gizmos" {
        v.gizmos = !v.gizmos;
        viewport_status("gizmos",v.gizmos);
    } else if action == "ui" {
        v.bounds = !v.bounds;
        viewport_status("UI bounds",v.bounds);
    } else if action == "hud" {
        v.hud = !v.hud;
        viewport_status("HUD",v.hud);
    } else if action == "clear" {
        v.hovered = -1;
        v.selected = -1;
        write_stderr("Viewport selection cleared\n");
    } else {
        write_stderr("Usage: /viewport on|off|toggle|outlines|gizmos|ui|hud|clear\n");
    }
    return true;
}

struct PickRay { origin: Vec3, direction: Vec3, limit: f64 }

fn viewport_hit(m: const Mat4&, ray: PickRay) -> f64 {
    // Half the sum of column lengths bounds the transformed unit cube
    // even under shear. Singular transforms use this sphere for picking.
    let center = v3(m.m[12],m.m[13],m.m[14]);
    let offset = v3_sub(center,ray.origin);
    let along = v3_dot(offset,ray.direction);
    let normal = v3_cross(offset,ray.direction);
    let distance = v3_dot(normal,normal);
    var radius: f64 = 0.0;
    for i in 3 { radius += v3_len(v3(m.m[4*i],m.m[4*i+1],m.m[4*i+2])); }
    radius = max(radius*0.5,0.25);
    if m.m[3] == 0.0 && m.m[7] == 0.0 && m.m[11] == 0.0 && m.m[15] == 1.0 {
        let bound = radius*1.000001;
        if distance > bound*bound || along+bound <= 0.0 || along-bound > ray.limit { return -1.0; }
    }
    let inverse,ok = mat4_try_inverse(m,0.0);
    if ok {
        let a = mat4_mul_point(inverse,ray.origin);
        let b = mat4_mul_dir(inverse,ray.direction);
        let origin = [a.x,a.y,a.z];
        let direction = [b.x,b.y,b.z];
        var valid = true;
        var lo: f64 = 0.0;
        var hi = ray.limit;
        for i in 3 {
            let d = direction[i];
            let o = origin[i];
            if !is_finite_f64(o) || !is_finite_f64(d) { valid = false; break; }
            if d == 0.0 {
                if o < -0.5 || o > 0.5 { return -1.0; }
            } else {
                let inv = 1.0/d;
                let t0 = (-0.5-o)*inv;
                let t1 = (0.5-o)*inv;
                lo = max(lo,min(t0,t1));
                hi = min(hi,max(t0,t1));
                if lo > hi { return -1.0; }
            }
        }
        if valid { return if lo > 0.0 { lo } else { hi }; }
    }
    if distance > radius*radius { return -1.0; }
    let half = sqrt(radius*radius-distance);
    return if along > half { along-half } else { along+half };
}

fn viewport_pick(p: const f32[:], lay: const PacketLayout&, px: f32, py: f32, w: i64, h: i64) -> i64 {
    if lay.draws_count == 0 || px < 0.0 || py < 0.0 || px >= w as f32 || py >= h as f32 { return -1; }
    let proj = p[HDR_PROJECTION..HDR_PROJECTION+16];
    let projection = mat4_from_f32(proj,0);
    let view = mat4_from_f32(p,HDR_VIEW);
    let matrix = mat4_mul(projection,view);
    let inverse,ok = mat4_try_inverse(matrix,0.0);
    if !ok { return -1; }
    let reversed = camera_reversed(proj,false) || (proj[11] == 0.0 && proj[15] != 0.0 && proj[10]/proj[15] > 0.0);
    let x = 2.0*(px as f64)/(w as f64)-1.0;
    let y = 1.0-2.0*(py as f64)/(h as f64);
    let z: f64 = if reversed { 1.0 } else { 0.0 };
    let near = mat4_mul_v4(inverse,x,y,z,1.0);
    let far = mat4_mul_v4(inverse,x,y,1.0-z,1.0);
    if near.w == 0.0 { return -1; }
    let origin = v3(near.x/near.w,near.y/near.w,near.z/near.w);
    let delta = if far.w == 0.0 {
        v3_scale(v3(far.x,far.y,far.z),if near.w < 0.0 { -1.0 } else { 1.0 })
    } else { v3_sub(v3(far.x/far.w,far.y/far.w,far.z/far.w),origin) };
    let length = v3_len(delta);
    if length <= 0.0 || !is_finite_f64(length) { return -1; }
    let ray = PickRay { origin,v3_scale(delta,1.0/length),if far.w == 0.0 { 1.0e300 } else { length } };
    var nearest: i64 = -1;
    var best = ray.limit;
    for i in lay.draws_count {
        let m = mat4_from_f32(p,lay.draws_start+i*DRAW_FLOATS+LANE_DRAW_TRANSFORM);
        let t = viewport_hit(m,ray);
        if t > 0.0 && (t < best || (nearest < 0 && t == best)) {
            nearest = i;
            best = t;
        }
    }
    return nearest;
}

fn viewport_update(v: Viewport&, p: const f32[:], lay: const PacketLayout&, w: i64, h: i64, calls: i64) {
    v.calls = calls;
    if v.pending {
        v.pending = false;
        v.selected = viewport_pick(p,lay,v.click_x,v.click_y,w,h);
        v.hovered = v.selected;
    } else { v.hovered = viewport_pick(p,lay,v.x,v.y,w,h); }
}
