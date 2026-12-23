// Camera-space light bins used by lights.wgsl. Reflection captures have
// their own camera and keep their separate one-cluster assignment.
import std;
import binary;
import math;
import dictionary;
import math_ext;
import packets;
import protocol;
import gpu;
import gpu_wire;
import gpu_culling;

const LIGHT_X: i64 = 16;
const LIGHT_Y: i64 = 9;
const LIGHT_Z: i64 = 24;
const LIGHT_CELLS: i64 = LIGHT_X*LIGHT_Y*LIGHT_Z;
const LIGHT_LIMIT: i64 = 256;

struct LightSphere {
    center: Vec3,
    radius: f64,
}

struct LightSlices {
    near: f64, far: f64, scale: f64, bias: f64, linear: bool,
}

// Half-open bounds. Empty boxes can compare equal across frames even
// when the light or camera moves outside the field of view.
struct LightBox {
    x0: i64 = 0, x1: i64 = 0, y0: i64 = 0, y1: i64 = 0, z0: i64 = 0, z1: i64 = 0,
}

struct LightSpan {
    start: u32 = 0, count: u32 = 0,
}

fn light_sphere(view: const Mat4&, p: const f32[:], at: i64) -> LightSphere {
    var center = v3(p[at],p[at+1],p[at+2]);
    var radius: f64 = p[at+LANE_LIGHT_RADIUS];
    let outer: f64 = p[at+LANE_LIGHT_OUTER];
    if outer > 0.0 {
        let d = at+LANE_LIGHT_DIRECTION;
        let direction = v3(p[d],p[d+1],p[d+2]);
        let length = v3_len(direction);
        if length > 0.0 {
            let axis = v3_scale(direction,1.0/length);
            if outer >= 0.7071067811865476 {
                radius /= 2.0*outer;
                center = v3_add(center,v3_scale(axis,radius));
            } else {
                center = v3_add(center,v3_scale(axis,radius*outer));
                radius *= sqrt(1.0-outer*outer);
            }
        }
    }
    return LightSphere {mat4_mul_point(view,center),radius};
}

fn light_depth(inverse: const Mat4&, z: f64) -> f64 {
    let v = mat4_mul_v4(inverse,0.0,0.0,z,1.0);
    if abs_f64(v.w) < 1e-12 { return binary::f64_of_bits(0x7ff0000000000000); }
    return -v.z/v.w;
}

fn light_slices(proj: const Mat4&, farthest: f64) -> LightSlices {
    let inverse = mat4_inverse(proj);
    let z0 = light_depth(inverse,0.0);
    let z1 = light_depth(inverse,1.0);
    let near = max_f64(0.0001,min_f64(z0,z1));
    var far = max_f64(z0,z1);
    if !is_finite_f64(far) || far <= near { far = max_f64(farthest,near*2.0); }
    let slices = LIGHT_Z as f64;
    if proj.m[11] == 0.0 {
        return LightSlices {near,far,slices/(far-near),-near*slices/(far-near),true};
    }
    let scale = slices/log_pure(far/near);
    return LightSlices {near,far,scale,-log_pure(near)*scale,false};
}

fn light_bin(x: f64, size: i64) -> i64 {
    return clamp_f64(floor(x),0.0,(size-1) as f64) as! i64;
}

fn light_slice(z: f64, s: const LightSlices&) -> i64 {
    let depth = if s.linear { z } else { log_pure(max_f64(z,0.000001)) };
    return light_bin(depth*s.scale+s.bias,LIGHT_Z);
}

fn light_box(sphere: LightSphere, proj: const Mat4&, s: const LightSlices&) -> LightBox {
    let c = sphere.center;
    let r = sphere.radius;
    let lo = max_f64(s.near,-c.z-r);
    let hi = min_f64(s.far,-c.z+r);
    if lo > hi { return LightBox {}; }
    var xmin = 1e100;
    var xmax = -1e100;
    var ymin = 1e100;
    var ymax = -1e100;
    for i in 8 {
        let x = if (i & 1) == 0 { c.x-r } else { c.x+r };
        let y = if (i & 2) == 0 { c.y-r } else { c.y+r };
        let z = if (i & 4) == 0 { -lo } else { c.z-r };
        let v = mat4_mul_v4(proj,x,y,z,1.0);
        let u = v.x/v.w;
        let t = v.y/v.w;
        xmin = min_f64(xmin,u);
        xmax = max_f64(xmax,u);
        ymin = min_f64(ymin,t);
        ymax = max_f64(ymax,t);
    }
    if xmax < -1.0 || xmin > 1.0 || ymax < -1.0 || ymin > 1.0 { return LightBox {}; }
    return LightBox {
        light_bin((0.5+0.5*xmin)*LIGHT_X,LIGHT_X),light_bin((0.5+0.5*xmax)*LIGHT_X,LIGHT_X)+1,
        light_bin((0.5-0.5*ymax)*LIGHT_Y,LIGHT_Y),light_bin((0.5-0.5*ymin)*LIGHT_Y,LIGHT_Y)+1,
        light_slice(lo,s),light_slice(hi,s)+1,
    };
}

// Most cells see a list shared by many of their neighbours. Keep the
// positions of these lists stable when only one light crosses a tile.
fn light_masks(boxes: const LightBox[:], spans: LightSpan[:], ids: u32[>..]&,
               lists: dictionary<u64,LightSpan>&) {
    var masks: u64[LIGHT_CELLS] = [0;LIGHT_CELLS];
    for b,i in boxes {
        let bit = (1 as u64) << (i as u32);
        for z in b.z0..b.z1 {
            for y in b.y0..b.y1 {
                let row = (z*LIGHT_Y+y)*LIGHT_X;
                for x in b.x0..b.x1 { masks[row+x] |= bit; }
            }
        }
    }
    if lists.count == 0 || ids.len > LIGHT_CELLS {
        ids.clear();
        lists.clear();
    }
    var last: u64 = 0;
    var span = LightSpan {};
    for mask,i in masks {
        if mask == 0 { span = LightSpan {}; }
        else if mask != last {
            let saved = lists.get(mask);
            if saved { span = saved; }
            else {
                span = LightSpan {ids.len as u32,popcount(mask) as u32};
                var bits = mask;
                while bits != 0 {
                    ids.push(ctz(bits) as u32);
                    bits &= bits-1;
                }
                lists.insert(mask,span);
            }
        }
        last = mask;
        spans[i] = span;
    }
}

// More than 64 lights require explicit lists. Bound the total storage
// before appending the first 256 lights of each cell in packet order.
fn light_lists(boxes: const LightBox[:], spans: LightSpan[:], ids: u32[>..]&) {
    var counts: u32[LIGHT_CELLS] = [0;LIGHT_CELLS];
    for b in boxes {
        for z in b.z0..b.z1 {
            for y in b.y0..b.y1 {
                let row = (z*LIGHT_Y+y)*LIGHT_X;
                for x in b.x0..b.x1 {
                    if counts[row+x] < LIGHT_LIMIT { counts[row+x] += 1; }
                }
            }
        }
    }
    var first: u32 = 0;
    for n,i in counts {
        spans[i] = LightSpan {first,0};
        first += n;
    }
    ids.resize(first as i64,0);
    for b,i in boxes {
        for z in b.z0..b.z1 {
            for y in b.y0..b.y1 {
                let row = (z*LIGHT_Y+y)*LIGHT_X;
                for x in b.x0..b.x1 {
                    let k = row+x;
                    let span = spans[k];
                    if span.count < counts[k] {
                        ids[(span.start+span.count) as i64] = i as u32;
                        spans[k].count += 1;
                    }
                }
            }
        }
    }
}

// The shader needs the current slicing and target size even if the
// occupied boxes are unchanged. Return true when the group needs rebinding.
fn light_grid(g: GpuFrame&, p: const f32[:], lay: const PacketLayout&, uniform: u32, ranges: u32, indices: u32,
              capacity: i64&, previous: LightBox[>..]&, ids: u32[>..]&, lists: dictionary<u64,LightSpan>&,
              index_cache: u8[>..]&, range_cache: u8[>..]&) -> bool {
    let n = lay.lights_count;
    let area = p[HDR_AREA_LIGHT_COUNT];
    if n == 0 {
        g_words(g,[G_UPLOAD,uniform,0,48,0,0,0,0,0,0,0,0,0]);
        g_floats(g,[area,0.0,0.0]);
        return false;
    }
    let view = mat4_from_f32(p,HDR_VIEW);
    let proj = mat4_from_f32(p,HDR_PROJECTION);
    var spheres: LightSphere[>..] = [];
    var farthest: f64 = 1.0;
    for i in n {
        let sphere = light_sphere(view,p,lay.lights_start+i*LIGHT_FLOATS);
        farthest = max_f64(farthest,sphere.radius-sphere.center.z);
        spheres.push(sphere);
    }
    let s = light_slices(proj,farthest);
    g_words(g,[G_UPLOAD,uniform,0,48,LIGHT_X as u32,LIGHT_Y as u32,LIGHT_Z as u32,n as u32]);
    g_floats(g,[(LIGHT_X as f32)/(g.scene_w as f32),(LIGHT_Y as f32)/(g.scene_h as f32),
                s.scale as! f32,s.bias as! f32,if s.linear { 1.0 } else { 0.0 },area,0.0,0.0]);
    var boxes: LightBox[>..] = [];
    for sphere in spheres { boxes.push(light_box(sphere,proj,s)); }
    g.stats.cluster_input = ids.len*4+LIGHT_CELLS*8;
    if previous.len == n && bytes_of(previous[..]) == bytes_of(boxes[..]) { return false; }
    previous.clear();
    previous.append(boxes[..]);
    var spans: LightSpan[LIGHT_CELLS] = [LightSpan {};LIGHT_CELLS];
    if n <= 64 { light_masks(boxes,spans,ids,lists); }
    else {
        lists.clear();
        light_lists(boxes,spans,ids);
    }
    let grow = 4*ids.len > capacity;
    if grow {
        while capacity < 4*ids.len { capacity *= 2; }
        g_words(g,[G_BUFFER,indices,capacity as u32,G_BUF_STORAGE]);
    }
    g.stats.cluster_input = ids.len*4+LIGHT_CELLS*8;
    g.stats.cluster_upload = resident_upload(g,indices,index_cache,bytes_of(ids[..]),grow);
    g.stats.cluster_upload += resident_upload(g,ranges,range_cache,bytes_of(spans[..]),false);
    return grow;
}

// Ultra traces the lights that cast shadows, so its material pass takes the
// others from lists of their own. The slicing is the main grid's.
fn untraced_lights(g: GpuFrame&, p: const f32[:], lay: const PacketLayout&, all: const LightBox[:],
                   ranges: u32, indices: u32, capacity: i64&) -> bool {
    var boxes: LightBox[>..] = [];
    for b,i in all {
        if p[lay.lights_start+i*LIGHT_FLOATS+LANE_LIGHT_SHADOW] != 0.0 { boxes.push(LightBox {}); }
        else { boxes.push(b); }
    }
    var spans: LightSpan[LIGHT_CELLS] = [LightSpan {};LIGHT_CELLS];
    var ids: u32[>..] = [];
    light_lists(boxes,spans,ids);
    let grow = 4*ids.len > capacity;
    if grow {
        while capacity < 4*ids.len { capacity *= 2; }
        g_words(g,[G_BUFFER,indices,capacity as u32,G_BUF_STORAGE]);
    }
    if ids.len > 0 { g_upload(g,indices,0,bytes_of(ids[..])); }
    g_upload(g,ranges,0,bytes_of(spans[..]));
    g.stats.cluster_upload += ids.len*4+LIGHT_CELLS*8;
    return grow;
}

// A reflection camera sees in every direction. All six faces share
// one list of lights that can reach the capture's bounding sphere.
struct CaptureLights {
    group: u32 = 0, uniform: u32 = 0, ranges: u32 = 0, indices: u32 = 0,
}

fn capture_lights(g: GpuFrame&, c: CaptureLights&, p: const f32[:], lay: const PacketLayout&,
                  position: const f32[:], far: f32) {
    if c.group == 0 {
        c.group = g_id(g);
        c.uniform = g_buffer(g,48,G_BUF_UNIFORM);
        c.ranges = g_buffer(g,8,G_BUF_STORAGE);
        c.indices = g_buffer(g,LIGHT_LIMIT*4,G_BUF_STORAGE);
    }
    var ids: u32[>..] = [];
    for i in lay.lights_count {
        let at = lay.lights_start+i*LIGHT_FLOATS;
        let x = p[at]-position[0];
        let y = p[at+1]-position[1];
        let z = p[at+2]-position[2];
        if sqrt(x*x+y*y+z*z) <= far+p[at+LANE_LIGHT_RADIUS] {
            ids.push(i as u32);
            if ids.len == LIGHT_LIMIT { break; }
        }
    }
    g_words(g,[G_UPLOAD,c.uniform,0,48,1,1,1,lay.lights_count as u32,0,0,0,0,0,0,0,0,
               G_UPLOAD,c.ranges,0,8,0,ids.len as u32]);
    if ids.len > 0 { g_upload(g,c.indices,0,bytes_of(ids[..])); }
}
