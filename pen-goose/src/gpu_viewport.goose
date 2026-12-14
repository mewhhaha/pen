// Renderer-owned inspection layers. These are appended to GPU uploads
// after game content, without changing packets, hashes or save data.
import std;
import binary;
import math_ext;
import packets;
import protocol;
import viewport;
import ui_tree;

const VIEW_GOLD: f32[4] = [1.6,1.25,0.15,1.0];
const VIEW_STYLES: f32[25] = [
    2.0,0.0,0.0,
    1.6,1.25,0.15,1.0, 0.2,0.65,0.85,0.7, 4.0,1.0,0.0,
    0.25,0.9,1.4,0.95, 0.15,0.45,0.65,0.5, 2.5,1.0,0.0
];

fn viewport_targets(v: const Viewport&, count: i64, targets: u32[>..]&) {
    if !v.showing || !v.outlines { return; }
    for id,i in [v.selected,v.hovered] {
        if id < 0 || id >= count { continue; }
        if targets.len == 0 { targets.resize(count,0); }
        if targets[id] == 0 { targets[id] = (i+1) as u32; }
    }
}

fn view_line(lines: f32[>..]&, a: f32[3], b: f32[3], color: f32[4], width: f32,
             dash: f32, gap: f32, flags: i64) {
    lines.append([a[0],a[1],a[2],width,b[0],b[1],b[2],dash]);
    lines.append(color);
    lines.append([gap,1.25,1.0,flags as f32]);
}

fn view_corner(m: const f32[:], mask: i64) -> f32[3] {
    var point: f32[3] = [0.0;3];
    for axis in 3 {
        let factor: f32 = if (mask & (1<<axis)) == 0 { -0.5 } else { 0.5 };
        for j in 3 { point[j] += m[4*axis+j]*factor; }
    }
    for j in 3 { point[j] += m[12+j]; }
    return point;
}

fn view_gizmos(lines: f32[>..]&, selected: i64, p: const f32[:], lay: const PacketLayout&) {
    for axis in 3 {
        var tip: f32[3] = [0.0;3];
        tip[axis] = 1.0;
        var color: f32[4] = [0.0,0.0,0.0,1.0];
        color[axis] = 1.0;
        view_line(lines,[0.0;3],tip,color,1.5,0.0,0.0,0);
    }
    if selected >= 0 && selected < lay.draws_count {
        let at = lay.draws_start+selected*DRAW_FLOATS+LANE_DRAW_TRANSFORM;
        let m = p[at..at+16];
        let origin = [m[12],m[13],m[14]];
        for axis in 3 {
            var tip = origin;
            for j in 3 { tip[j] += m[axis*4+j]; }
            view_line(lines,origin,tip,VIEW_GOLD,2.5,0.0,0.0,0);
            let bit: i64 = 1<<axis;
            for mask in 8 {
                if (mask&bit) == 0 {
                    view_line(lines,view_corner(m,mask),view_corner(m,mask|bit),VIEW_GOLD,2.5,0.0,0.0,0);
                }
            }
        }
    }
    let light: f32[4] = [1.25,0.83,0.27,0.9];
    for i in min(lay.lights_count,32) {
        let at = lay.lights_start+i*LIGHT_FLOATS;
        let center = [p[at],p[at+1],p[at+2]];
        let r = p[at+LANE_LIGHT_RADIUS];
        for axis in 3 {
            var a = center;
            var b = center;
            a[axis] -= 0.15;
            b[axis] += 0.15;
            view_line(lines,a,b,light,1.5,0.0,0.0,0);
        }
        if r <= 0.0 { continue; }
        var previous = [center[0],center[1],center[2]-r];
        for j in 48 {
            let angle = (6.283185307179586 as f32)*(((j+1)%48) as f32)/48.0;
            let next = [center[0]-r*(sin_pure(angle) as f32),center[1],center[2]-r*(cos_pure(angle) as f32)];
            view_line(lines,previous,next,light,1.0,5.0,4.0,if j == 0 { 0 } else { 2 });
            previous = next;
        }
    }
}

fn viewport_lines(v: const Viewport&, p: const f32[:], lay: const PacketLayout&, w: f32, h: f32, lines: f32[>..]&) {
    if !v.showing { return; }
    lines.append([0.28,0.5]);
    if v.gizmos { view_gizmos(lines,v.selected,p,lay); }
    if !v.bounds || lay.ui_count == 0 { return; }
    var nodes: InterfaceNode[>..] = [];
    interface_nodes(p[lay.ui_start..lay.services_start],false,nodes);
    for n in nodes {
        let x = n.x*w;
        let y = n.y*h;
        let right = (n.x+n.w)*w;
        let bottom = (n.y+n.h)*h;
        if !n.included || right <= x || bottom <= y || right <= 0.0 || bottom <= 0.0 || x >= w || y >= h ||
           !is_finite_f32(x) || !is_finite_f32(y) || !is_finite_f32(right) || !is_finite_f32(bottom) { continue; }
        let xs = [x,right,right,x,x];
        let ys = [y,y,bottom,bottom,y];
        for j in 4 {
            let a = [xs[j],ys[j],0.0];
            let b = [xs[j+1],ys[j+1],0.0];
            if n.focused { view_line(lines,a,b,[1.0,0.18,0.85,1.0],2.0,0.0,0.0,1); }
            else { view_line(lines,a,b,[0.34,0.82,0.89,0.75],1.25,5.0,3.0,if j == 0 { 1 } else { 3 }); }
        }
    }
}

// Shape records follow the same 40-lane storage layout as gpu_shapes.
fn view_pill(data: f32[>..]&, rect: f32[4], color: f32[4]) {
    data.append(rect);
    data.append([0.0;4]);
    data.append(color);
    data.append([1.0;4]);
    data.append([0.0;8]);
    data.push(binary::f32_of_bits(2));
    data.append([0.0;11]);
    data.append([0.5,0.5,0.0,0.0]);
}

fn viewport_hud(v: const Viewport&, lay: const PacketLayout&, w: f32, h: f32, data: f32[>..]&) {
    if !v.showing || !v.hud { return; }
    let scale = min(min(w/104.0,h/88.0),1.0);
    let margin = 12.0*scale;
    let card = min(w-2.0*margin,216.0*scale);
    let left = w-margin-card;
    let x = left+margin;
    let width = card-2.0*margin;
    data.append([left,margin,card,64.0*scale,10.0,10.0,10.0,10.0]);
    data.append([0.024,0.036,0.060,0.88,1.0,1.0,1.0,1.0,0.24,0.37,0.51,0.55,0.0,0.0,0.0,0.55]);
    data.append([0.0,1.5,0.0,0.0,0.0,3.0,8.0,0.0,0.0,0.0,0.0,0.0,0.5,0.5,0.0,0.0]);
    let track: f32[4] = [0.13,0.18,0.25,0.85];
    let load = min((v.calls as f32)/(max(1,lay.draws_count) as f32),1.0);
    let y = margin+margin;
    let height = 6.0*scale;
    view_pill(data,[x,y,width,height],track);
    let colors: f32[12] = [0.22,0.81,0.40,1.0,1.0,0.65,0.16,1.0,1.0,0.22,0.22,1.0];
    for i in 2 {
        let start = (i as f32)*0.5;
        if load <= start { break; }
        data.append([x+width*start,y,width*0.5,height,0.0,0.0,0.0,0.0]);
        data.append(colors[4*i..4*i+8]);
        data.append([0.0;8]);
        data.append([0.0,0.0,binary::f32_of_bits(1),0.0,0.0,0.0,0.0,height*0.5]);
        data.append([x,y,width*load,height,0.5,0.5,0.0,0.0]);
    }
    var color: f32[4] = [0.23,0.29,0.39,0.85];
    if v.selected >= 0 && v.selected < lay.draws_count { color = VIEW_GOLD; }
    view_pill(data,[x,margin+27.0*scale,28.0*scale,11.0*scale],color);
    let ui_y = margin+46.0*scale;
    view_pill(data,[x,ui_y,width,5.0*scale],track);
    if lay.ui_count > 0 {
        let fraction = (min(lay.ui_count,64) as f32)/64.0;
        view_pill(data,[x,ui_y,width*fraction,5.0*scale],[0.24,0.70,0.92,0.9]);
    }
}
