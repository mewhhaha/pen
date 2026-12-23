// Dynamic diffuse global illumination. Each volume traces the same mesh
// pool, then publishes bordered octahedral tiles alongside the BRDF table.
import std;
import math;
import binary;
import packets;
import asset_data;
import protocol;
import math_ext;
import scene_data;
import gpu;
import gpu_wire;
import gpu_environment;
import ray_scene;
import scene_lights;

struct ProbeGrid {
    origin: f32[3] = [0.0;3], step: f32[3] = [0.0;3], dims: i64[3] = [0;3],
    rays: i64 = 0, hysteresis: f32 = 0.0,
    scroll: i64[3] = [0;3], delta: i64[3] = [0;3],
    frame: i64 = 0,
    uniform: u32 = 0, pack: u32 = 0, offsets: u32 = 0, hits: u32 = 0,
    light: u32 = 0, distance: u32 = 0, light_tmp: u32 = 0, distance_tmp: u32 = 0,
    trace: u32 = 0, blend: u32 = 0, relocate: u32 = 0, publish: u32 = 0,
    border_light: u32 = 0, border_distance: u32 = 0,
}

// Refresh the whole lattice while its history settles. Later rank cells
// by visibility, age, changed geometry and lights, and newly exposed space.
struct ProbeAge { age: i64 = 0, settling: i64 = 0, visible: bool = false }
struct ProbeOrder { score: i64, id: i64, slot: i64 }
struct ProbeSchedule {
    cells: ProbeAge[256] = [ProbeAge {};256],
    lights: f32[768] = [0.0;768],
    count: i64 = 0,
    sky: f32[16] = [0.0;16],
}

fn grid_mark(dirty: bool[:], grid: const ProbeGrid&, bounds: const RayBox&) {
    var lo: i64[3] = [0;3];
    var hi: i64[3] = [0;3];
    for k in 3 {
        lo[k] = min(grid.dims[k],max(0,floor((bounds.lo[k]-grid.origin[k])/grid.step[k]) as! i64));
        hi[k] = min(grid.dims[k],max(0,ceil((bounds.hi[k]-grid.origin[k])/grid.step[k]) as! i64)+1);
    }
    for y in lo[1]..hi[1] {
        for z in lo[2]..hi[2] {
            for x in lo[0]..hi[0] { dirty[(y*grid.dims[2]+z)*grid.dims[0]+x] = true; }
        }
    }
}

fn grid_light_bounds(light: const f32[:]) -> RayBox {
    var bounds = RayBox {};
    for k in 3 { bounds.lo[k] = light[k]-light[3]; bounds.hi[k] = light[k]+light[3]; }
    return bounds;
}

fn grid_plan(stats: DrawStats&, s: ProbeSchedule&, grid: const ProbeGrid&, p: const f32[:], lights: const f32[:],
             edits: const RayBox[:], data: f32[:]) -> i64 {
    let n = grid.dims[0]*grid.dims[1]*grid.dims[2];
    let full = grid.frame < 12;
    let new_sky = s.sky[..] != data[8..24];
    copy_lanes(s.sky,0,data[8..24]);
    var dirty: bool[256] = [false;256];
    if !full && !new_sky {
        for box in edits { grid_mark(dirty,grid,box); }
        for i in max(s.count,lights.len)/12 {
            let at = i*12;
            if at < s.count && at < lights.len && s.lights[at..at+12] == lights[at..at+12] { continue; }
            if at < s.count {
                let old = grid_light_bounds(s.lights[at..at+12]);
                grid_mark(dirty,grid,old);
            }
            if at < lights.len {
                let changed = grid_light_bounds(lights[at..at+12]);
                grid_mark(dirty,grid,changed);
            }
        }
    }
    s.count = lights.len;
    copy_lanes(s.lights,0,lights);
    let proj = mat4_from_f32(p,HDR_PROJECTION);
    let view = mat4_from_f32(p,HDR_VIEW);
    let vp = mat4_mul(proj,view);
    let frustum = clipping_planes(vp);
    let radius = v3_len(v3(grid.step[0],grid.step[1],grid.step[2]));
    var rank: ProbeOrder[>..] = [];
    var hot: i64 = 0;
    var required: i64 = 0;
    for id in n {
        let coords = [id%grid.dims[0],id/(grid.dims[0]*grid.dims[2]),(id/grid.dims[0])%grid.dims[2]];
        var pos: f32[3] = [0.0;3];
        var wrapped: i64[3] = [0;3];
        var fresh = false;
        for k in 3 {
            let shifted = coords[k]+grid.delta[k];
            if shifted < 0 || shifted >= grid.dims[k] { fresh = true; }
            wrapped[k] = ((coords[k]+grid.scroll[k])%grid.dims[k]+grid.dims[k])%grid.dims[k];
            pos[k] = grid.origin[k]+(coords[k] as f32)*grid.step[k];
        }
        let slot = (wrapped[1]*grid.dims[2]+wrapped[2])*grid.dims[0]+wrapped[0];
        let visible = intersects(frustum,v3(pos[0],pos[1],pos[2]),radius);
        if fresh { stats.scroll_in += 1; }
        if fresh { s.cells[slot] = ProbeAge {}; }
        if full { s.cells[slot] = ProbeAge {visible: visible}; continue; }
        var cell = s.cells[slot];
        if new_sky || dirty[id] || fresh || (visible && !cell.visible) { cell.settling = 6; }
        cell.age += 1;
        cell.visible = visible;
        s.cells[slot] = cell;
        var rate: i64 = if visible { 2 } else { 1 };
        if cell.settling > 0 { rate += 2; hot += 1; }
        var priority = rate*cell.age;
        if fresh || cell.age >= 8 { priority = 255; required += 1; }
        rank.push(ProbeOrder {priority*256+((id*157)&255),id,slot});
    }
    if full { return 0; }
    let count = min(n,max(required,(n+3)/4+(hot+3)/4));
    if count < n { sort(rank) { a,b => a.score > b.score }; }
    for item,i in rank[..count] {
        s.cells[item.slot].age = 0;
        if s.cells[item.slot].settling > 0 { s.cells[item.slot].settling -= 1; }
        let at = 52+i/4;
        let word = binary::bits_of_f32(data[at]) | ((item.id as u32) << ((i%4)*8));
        data[at] = binary::f32_of_bits(word);
    }
    if count == n { return 0; }
    data[51] = binary::f32_of_bits(count as u32);
    return count;
}


struct IndirectLight {
    schedules: ProbeSchedule[2] = [ProbeSchedule {};2],
    grids: ProbeGrid[2] = [ProbeGrid {};2],
    trace_layout: u32 = 0, blend_layout: u32 = 0, edge_layout: u32 = 0,
    move_layout: u32 = 0, pack_layout: u32 = 0,
    trace: u32 = 0, blend_light: u32 = 0, blend_distance: u32 = 0,
    border_light: u32 = 0, border_distance: u32 = 0, relocate: u32 = 0, publish: u32 = 0,
    lights: u32 = 0,
}

fn indirect_init(g: GpuFrame&, d: IndirectLight&) {
    let source = embed_file("../../crates/pen-render/src/shaders/ddgi.wgsl");
    var code: u8[>..] = [];
    code.append(traversal_source(g.ray_query));
    code.append("\n");
    traversal_shader(code,source,g.ray_query);
    let shader = g_shader(g,code);
    d.trace_layout = g_id(g);
    d.blend_layout = g_id(g);
    d.edge_layout = g_id(g);
    d.move_layout = g_id(g);
    d.pack_layout = g_id(g);
    d.lights = g_buffer(g,64*48,G_BUF_STORAGE);
    g_words(g,[G_LAYOUT,d.trace_layout,11,0,G_CS,G_BIND_UNIFORM,0,0,
               1,G_CS,traversal_binding(g.ray_query),0,0,2,G_CS,G_BIND_STORAGE,0,0,3,G_CS,G_BIND_STORAGE,0,0,4,G_CS,G_BIND_STORAGE,0,0,
               5,G_CS,G_BIND_IMAGE,G_D2,0,6,G_CS,G_BIND_IMAGE,G_D2,0,7,G_CS,G_BIND_SAMPLER,0,0,
               8,G_CS,G_BIND_MUTABLE,0,0,9,G_CS,G_BIND_STORAGE,0,0,10,G_CS,G_BIND_STORAGE,0,0,
               G_LAYOUT,d.blend_layout,6,0,G_CS,G_BIND_UNIFORM,0,0,1,G_CS,G_BIND_STORAGE,0,0,
               2,G_CS,G_BIND_FLOAT,G_D2,0,3,G_CS,G_BIND_FLOAT,G_D2,0,
               4,G_CS,G_BIND_WRITE,G_D2,G_RGBA16F,5,G_CS,G_BIND_WRITE,G_D2,G_RGBA16F,
               G_LAYOUT,d.edge_layout,2,1,G_CS,G_BIND_FLOAT,G_D2,0,2,G_CS,G_BIND_WRITE,G_D2,G_RGBA16F,
               G_LAYOUT,d.move_layout,3,0,G_CS,G_BIND_UNIFORM,0,0,1,G_CS,G_BIND_STORAGE,0,0,11,G_CS,G_BIND_MUTABLE,0,0,
               G_LAYOUT,d.pack_layout,6,0,G_CS,G_BIND_UNIFORM,0,0,1,G_CS,G_BIND_UNIFORM,0,0,
               2,G_CS,G_BIND_FLOAT,G_D2,0,3,G_CS,G_BIND_FLOAT,G_D2,0,
               4,G_CS,G_BIND_MUTABLE,0,0,10,G_CS,G_BIND_STORAGE,0,0]);
    d.trace = g_compute(g,shader,"ddgi_trace_probes",[d.trace_layout]);
    d.blend_light = g_compute(g,shader,"ddgi_blend_irradiance",[d.blend_layout]);
    d.blend_distance = g_compute(g,shader,"ddgi_blend_visibility",[d.blend_layout]);
    d.border_light = g_compute(g,shader,"ddgi_border_irradiance",[d.edge_layout]);
    d.border_distance = g_compute(g,shader,"ddgi_border_visibility",[d.edge_layout]);
    d.relocate = g_compute(g,shader,"ddgi_relocate_probes",[d.move_layout]);
    d.publish = g_compute(g,shader,"ddgi_pack_cascade",[d.pack_layout]);
}

fn grid_buffers(g: GpuFrame&, grid: ProbeGrid&, d: const IndirectLight&, probes: u32) {
    if grid.uniform == 0 {
        grid.uniform = g_buffer(g,116*4,G_BUF_UNIFORM);
        grid.pack = g_buffer(g,32,G_BUF_UNIFORM);
        grid.offsets = g_id(g);
        grid.hits = g_id(g);
        grid.light = g_id(g);
        grid.distance = g_id(g);
        grid.light_tmp = g_id(g);
        grid.distance_tmp = g_id(g);
        grid.trace = g_id(g);
        grid.blend = g_id(g);
        grid.relocate = g_id(g);
        grid.publish = g_id(g);
        grid.border_light = g_id(g);
        grid.border_distance = g_id(g);
    }
    let cols = (grid.dims[0]*grid.dims[2]) as u32;
    let rows = grid.dims[1] as u32;
    let flags = G_TEX_SAMPLE|G_TEX_STORAGE|G_TEX_READ;
    g_words(g,[G_BUFFER,grid.offsets,cols*rows*16,G_BUF_STORAGE,
               G_BUFFER,grid.hits,cols*rows*(grid.rays as u32)*16,G_BUF_STORAGE,
               G_TEXTURE,grid.light,cols*10,rows*10,1,1,1,G_RGBA16F,flags,G_D2,
               G_TEXTURE,grid.light_tmp,cols*10,rows*10,1,1,1,G_RGBA16F,flags,G_D2,
               G_TEXTURE,grid.distance,cols*18,rows*18,1,1,1,G_RGBA16F,flags,G_D2,
               G_TEXTURE,grid.distance_tmp,cols*18,rows*18,1,1,1,G_RGBA16F,flags,G_D2]);
    g_bind(g,grid.blend,d.blend_layout,[grid.uniform,grid.hits,grid.light,grid.distance,grid.light_tmp,grid.distance_tmp]);
    g_words(g,[G_GROUP,grid.border_light,d.edge_layout,2,1,grid.light_tmp,0,0,2,grid.light,0,0,
               G_GROUP,grid.border_distance,d.edge_layout,2,1,grid.distance_tmp,0,0,2,grid.distance,0,0,
               G_GROUP,grid.relocate,d.move_layout,3,0,grid.uniform,0,0,1,grid.hits,0,0,11,grid.offsets,0,0,
               G_GROUP,grid.publish,d.pack_layout,6,0,grid.uniform,0,0,1,grid.pack,0,0,
               2,grid.light,0,0,3,grid.distance,0,0,4,probes,0,0,10,grid.offsets,0,0]);
}

fn indirect_lights(p: const f32[:], lay: const PacketLayout&, out: f32[>..]&) {
    ray_local_lights(p,lay,out,false);
}

// Ultra traces at most this many lights, in packet order.
const TRACED_LIGHTS: i64 = 256;

// Point and spot lights that ask for shadows. Ultra traces these.
fn traced_light(light: const f32[:]) -> bool {
    return light[LANE_LIGHT_RADIUS] > 0.0001 && light[LANE_LIGHT_SHADOW] != 0.0;
}

// Reservoirs name lights by their place in this list.
fn traced_ids(p: const f32[:], lay: const PacketLayout&, out: f32[>..]&) {
    for i in lay.lights_count {
        let at = lay.lights_start+i*LIGHT_FLOATS;
        if !traced_light(p[at..at+LIGHT_FLOATS]) { continue; }
        if out.len == TRACED_LIGHTS { break; }
        out.push(p[at+LANE_LIGHT_ID]);
    }
}

fn casts_local(p: const f32[:], lay: const PacketLayout&) -> bool {
    for i in lay.lights_count {
        let at = lay.lights_start+i*LIGHT_FLOATS;
        if traced_light(p[at..at+LIGHT_FLOATS]) { return true; }
    }
    return false;
}

fn ray_local_lights(p: const f32[:], lay: const PacketLayout&, out: f32[>..]&, points: bool) {
    let count = if points { 0 } else { p[HDR_AREA_LIGHT_COUNT] as i64 };
    let limit = if points { TRACED_LIGHTS } else { 64 };
    for i in lay.lights_count+count {
        if out.len >= limit*12 { break; }
        var light: f32[12] = [0.0;12];
        var dir: f32[3] = [0.0;3];
        light[7] = -1.0; light[11] = -1.0;
        if i < lay.lights_count {
            let at = lay.lights_start+i*LIGHT_FLOATS;
            if p[at+LANE_LIGHT_RADIUS] <= 0.0001 { continue; }
            if points && !traced_light(p[at..at+LIGHT_FLOATS]) { continue; }
            copy_lanes(light,0,p[at..at+7]);
            for k in 3 { dir[k] = p[at+LANE_LIGHT_DIRECTION+k]; }
            if p[at+LANE_LIGHT_OUTER] > 0.0 {
                light[7] = p[at+LANE_LIGHT_OUTER];
                light[11] = max(p[at+LANE_LIGHT_INNER],light[7]+0.0001);
            }
        } else {
            let at = lay.area_start+(i-lay.lights_count)*AREA_LIGHT_FLOATS;
            let gain = p[at+LANE_AREA_LIGHT_INTENSITY];
            light[3] = p[at+LANE_AREA_LIGHT_RANGE];
            if light[3] <= 0.0001 || gain <= 0.00001 { continue; }
            let area = max(p[at+LANE_AREA_LIGHT_WIDTH],0.1)*max(p[at+LANE_AREA_LIGHT_HEIGHT],0.1);
            let scale = min(8.0,max(0.25,area))*0.5;
            let r = at+LANE_AREA_LIGHT_RIGHT;
            let u = at+LANE_AREA_LIGHT_UP;
            for k in 3 {
                light[k] = p[at+LANE_AREA_LIGHT_POSITION+k];
                light[4+k] = p[at+LANE_AREA_LIGHT_COLOR+k]*gain*scale;
                let a = (k+1)%3;
                let b = (k+2)%3;
                dir[k] = p[r+a]*p[u+b]-p[r+b]*p[u+a];
            }
            if p[at+LANE_AREA_LIGHT_TWO_SIDED] == 0.0 && p[at+LANE_AREA_LIGHT_KIND] != 2.0 {
                light[7] = 0.0;
                light[11] = 0.25;
            }
        }
        let length = sqrt(dir[0]*dir[0]+dir[1]*dir[1]+dir[2]*dir[2]);
        if length > 0.000001 {
            for k in 3 { light[8+k] = dir[k]/length; }
        } else {
            light[9] = -1.0;
            if i < lay.lights_count { light[7] = -1.0; light[11] = -1.0; }
        }
        out.append(light[..]);
    }
}

fn indirect_sky(data: f32[:], p: const f32[:]) {
    let x = -p[HDR_LIGHT_DIRECTION];
    let y = -p[HDR_LIGHT_DIRECTION+1];
    let z = -p[HDR_LIGHT_DIRECTION+2];
    let len = sqrt(x*x+y*y+z*z);
    if len > 0.000001 { copy_lanes(data,8,[x/len,y/len,z/len]); }
    else { data[9] = 1.0; }
    var sum: f32 = 0.0;
    var ambient: f32 = 0.0;
    for k in 3 {
        data[12+k] = max(0.0,p[HDR_LIGHT_COLOR+k]);
        data[16+k] = max(0.0,p[HDR_SKY_ZENITH+k]);
        data[20+k] = max(0.0,p[HDR_SKY_HORIZON+k]);
        sum += data[16+k]+data[20+k];
        ambient += max(0.0,p[HDR_AMBIENT+k]);
    }
    if sum > 0.0001 { return; }
    let gradient = p[HDR_QUALITY_PHYSICAL_SKY] > 0.0 && ambient > 0.0001;
    let zenith: f32[3] = [0.85,1.05,1.35];
    let horizon: f32[3] = [1.15,1.12,1.05];
    for k in 3 {
        let a = max(0.0,p[HDR_AMBIENT+k]);
        data[16+k] = if gradient { a*zenith[k] } else { a };
        data[20+k] = if gradient { a*horizon[k] } else { a };
    }
}

fn grid_rotation(data: f32[:], frame: i64) {
    let f = (frame+1) as f64;
    let u1 = fract(f*0.7548776662466927);
    let u2 = fract(f*0.5698402909980532)*6.283185307179586;
    let u3 = fract(f*0.4301597090019468)*6.283185307179586;
    let x = (sqrt(1.0-u1)*sin_pure(u2)) as! f32;
    let y = (sqrt(1.0-u1)*cos_pure(u2)) as! f32;
    let z = (sqrt(u1)*sin_pure(u3)) as! f32;
    let w = (sqrt(u1)*cos_pure(u3)) as! f32;
    copy_lanes(data,24,[1.0-2.0*(y*y+z*z),2.0*(x*y+z*w),2.0*(x*z-y*w),0.75,
                        2.0*(x*y-z*w),1.0-2.0*(x*x+z*z),2.0*(y*z+x*w),frame as f32,
                        2.0*(x*z+y*w),2.0*(y*z-x*w),1.0-2.0*(x*x+y*y),0.0]);
}

// Authored grids move by whole cells. Large outdoor scenes have a near
// grid following the camera and a coarser one covering the entire scene.
fn grid_setup(grid: ProbeGrid&, bounds: const RayBox&, p: const f32[:], authored: bool, dual: bool, far: bool) -> bool {
    var dims: i64[3] = [8,4,8];
    var origin: f32[3] = [0.0;3];
    var spacing: f32[3] = [0.0;3];
    var rays: i64 = 128;
    grid.hysteresis = 0.85;
    let span_y = max(bounds.hi[1]-bounds.lo[1],1.0);
    if authored {
        for k in 3 {
            dims[k] = min(dims[k],max(2,p[HDR_PROBE_VOLUME_NX+k] as i64));
            origin[k] = p[HDR_PROBE_VOLUME_ORIGIN+k];
            spacing[k] = max(0.25,p[HDR_PROBE_VOLUME_SPACING]);
        }
        rays = 96;
    } else if dual && !far {
        dims = [6,3,6];
        spacing = [2.5,2.0,2.5];
        let view = mat4_from_f32(p,HDR_VIEW);
        let camera = mat4_inverse(view);
        for k in 3 {
            var c = camera.m[12+k] as! f32;
            if k == 1 { c = min(max(c,bounds.lo[k]+0.5),max(bounds.hi[k],bounds.lo[k]+1.0)); }
            origin[k] = c-0.5*((dims[k]-1) as f32)*spacing[k];
        }
        rays = 64;
        grid.hysteresis = 0.88;
    } else {
        if far {
            dims = [5,3,5];
            rays = 64;
            grid.hysteresis = 0.90;
        }
        for k in 3 {
            let span = bounds.hi[k]-bounds.lo[k];
            var margin = if far { max(0.5,span*0.08) } else { max(0.25,span*0.04) };
            var minimum: f32 = if far { 1.0 } else { 0.45 };
            if k == 1 {
                margin = if far { max(0.4,span_y*0.1) } else { max(0.35,span_y*0.08) };
                if far { minimum = 0.75; }
                origin[k] = bounds.lo[k]+min(0.55,span_y*(if far { 0.1 } else { 0.13 }));
            } else { origin[k] = bounds.lo[k]-margin; }
            spacing[k] = max(minimum,(bounds.hi[k]+margin-origin[k])/((dims[k]-1) as f32));
        }
    }
    var reset = grid.rays != rays || grid.dims[..] != dims[..];
    grid.delta = [0;3];
    for k in 3 {
        let delta = origin[k]-grid.origin[k];
        if authored || (dual && !far) {
            let cells = delta/spacing[k];
            let steps = if cells < 0.0 { ceil(cells-0.5) } else { floor(cells+0.5) };
            if grid.step[k] != spacing[k] || (authored && abs(cells-steps) > 0.0001) || abs(steps) > 1000000.0 { reset = true; }
            else { grid.delta[k] = steps as! i64; }
        } else if abs(delta) > (if far { 2.0 } else { 0.5 }) ||
                  abs(spacing[k]-grid.step[k]) > (if far { 1.0 } else { 0.25 }) { reset = true; }
    }
    if reset {
        grid.frame = 0;
        grid.rays = rays;
        grid.dims = dims;
        grid.step = spacing;
        grid.origin = origin;
        grid.scroll = [0;3];
        grid.delta = [0;3];
    } else {
        for k in 3 {
            grid.scroll[k] += grid.delta[k];
            grid.origin[k] += spacing[k]*(grid.delta[k] as f32);
        }
    }
    return reset;
}

fn grid_update(g: GpuFrame&, d: const IndirectLight&, grid: ProbeGrid&, pool: const RayPool&, p: const f32[:],
               table: u32, index: i64, cascades: i64, cursor: i64, lights: const f32[:], edits: const RayBox[:],
               schedule: ProbeSchedule&) -> i64 {
    let columns = (grid.dims[0]*grid.dims[2]) as u32;
    let rows = grid.dims[1] as u32;
    let probes = columns*rows;
    if p[HDR_EXPOSURE_CUT] > 0.0 { grid.frame = 0; }
    var data: f32[116] = [0.0;116];
    for k in 3 {
        data[k] = grid.origin[k];
        data[4+k] = grid.step[k];
        data[36+k] = binary::f32_of_bits(grid.dims[k] as u32);
        data[44+k] = binary::f32_of_bits(grid.scroll[k] as! u32);
        data[48+k] = binary::f32_of_bits(grid.delta[k] as! u32);
    }
    if grid.frame > 0 { data[3] = grid.hysteresis; }
    data[7] = 40.0;
    data[11] = 5.0;
    data[15] = 50.0;
    data[19] = 0.10;
    data[23] = 0.20;
    indirect_sky(data,p);
    grid_rotation(data,grid.frame);
    data[39] = binary::f32_of_bits(grid.rays as u32);
    data[40] = binary::f32_of_bits(pool.node_count as u32);
    data[41] = binary::f32_of_bits(pool.count as u32);
    data[42] = binary::f32_of_bits(pool.tri_count as u32);
    data[43] = binary::f32_of_bits(0xffffffff);
    data[47] = binary::f32_of_bits((lights.len/12) as u32);
    let work = grid_plan(g.stats,schedule,grid,p,lights,edits,data);
    let x = if work == 0 { columns } else { work as u32 };
    let h: u32 = if work == 0 { rows } else { 1 };
    g.stats.probes += (x*h) as i64;
    g.stats.rays += ((x*h) as i64)*grid.rays;
    g_upload(g,grid.uniform,0,bytes_of(data[..]));
    let visibility = cursor+(probes as i64)*100;
    let trace = p[HDR_QUALITY_RAY_TRACING] > 0.0;
    let entries = if trace { probes*162 } else { probes };
    g_words(g,[G_UPLOAD,grid.pack,0,32,index as u32,cascades as u32,cursor as u32,visibility as u32,0x3f800000,if trace { 0x3f800000 } else { 0 },0,0]);
    g_bind(g,grid.trace,d.trace_layout,[grid.uniform,pool.tree,pool.instances,pool.geometry,pool.triangles,
                                        grid.light,grid.distance,g.linear,grid.hits,d.lights,grid.offsets]);
    let y = 32+(index as u32)*112;
    g_stamp(g,G_SCENE_MS);
    g_words(g,[G_DISPATCH,d.trace,1,grid.trace,(x*h*(grid.rays as u32)+63)/64,1,1]);
    g_stamp(g,G_PROBE_TRACE_MS);
    g_words(g,[G_DISPATCH,d.blend_light,1,grid.blend,x,h,1,
               G_DISPATCH,d.blend_distance,1,grid.blend,x*2,h*2,1]);
    g_stamp(g,G_PROBE_BLEND_MS);
    g_words(g,[G_DISPATCH,d.border_light,1,grid.border_light,(columns*10+7)/8,(rows*10+7)/8,1,
               G_DISPATCH,d.border_distance,1,grid.border_distance,(columns*18+7)/8,(rows*18+7)/8,1]);
    g_stamp(g,G_PROBE_BORDERS_MS);
    g_words(g,[G_DISPATCH,d.relocate,1,grid.relocate,x,h,1]);
    g_stamp(g,G_PROBE_RELOCATE_MS);
    g_words(g,[G_DISPATCH,d.publish,1,grid.publish,(entries+63)/64,1,1,
               G_COPY,grid.light,table,columns*10,rows*10,0,y,
               G_COPY,grid.distance,table,columns*18,rows*18,0,y+40]);
    g_stamp(g,G_PROBE_PACK_MS);
    grid.frame += 1;
    return visibility+(probes as i64)*163;
}

fn indirect_update(g: GpuFrame&, d: IndirectLight&, env: GpuEnvironment&, pool: const RayPool&, edits: const RayBox[:],
                   p: const f32[:], lay: const PacketLayout&, sky: f32[:]) {
    if d.trace == 0 { indirect_init(g,d); }
    let b = pool.world;
    let authored = p[HDR_PROBE_VOLUME_NX] > 0.0 && p[HDR_PROBE_VOLUME_NY] > 0.0 &&
                   p[HDR_PROBE_VOLUME_NZ] > 0.0 && p[HDR_PROBE_VOLUME_SPACING] > 0.0;
    let dual = !authored && max(b.hi[0]-b.lo[0],b.hi[2]-b.lo[2]) > 16.0;
    let count = if dual { 2 } else { 1 };
    var lights: f32[>..] = [];
    indirect_lights(p,lay,lights);
    if lights.len > 0 { g_upload(g,d.lights,0,bytes_of(lights[..])); }
    var cursor: i64 = 16;
    for i in count {
        var grid = d.grids[i];
        if grid_setup(grid,b,p,authored,dual,i > 0) { grid_buffers(g,grid,d,env.probes); }
        var schedule = d.schedules[i];
        cursor = grid_update(g,d,grid,pool,p,env.table_image,i,count,cursor,lights,edits,schedule);
        d.schedules[i] = schedule;
        d.grids[i] = grid;
    }
    if !dual { d.grids[1].rays = 0; }
    sky[51] = 2.0;
    env.dirty = true;
}
