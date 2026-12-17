// Chart creation and UV-space rasterization for the offline lightmap baker.
import std;
import math;

struct BakeTriangle {
    pos: f32[9] = [0.0;9],
    normal: f32[9] = [0.0;9],
    uv: f32[6] = [0.0;6],
    authored: bool = false,
    chart: i64 = 0,
}

struct BakeCorner {
    face: i64,
    triangle: i64,
    xyz: f32[3] = [0.0;3],
}

struct BakeChart {
    u: f32 = 3.4028234e38, v: f32 = 3.4028234e38,
    w: f32 = -3.4028234e38, h: f32 = -3.4028234e38,
    x: i64 = 0, y: i64 = 0,
}

// Ties go away from zero. Widen before adding the half unit.
fn bake_round(value: f32) -> f32 {
    let magnitude = floor((abs(value) as f64)+0.5) as! f32;
    return if value < 0.0 { -magnitude } else { magnitude };
}

fn bake_unit(v: f32[:]) {
    let n = sqrt(v[0]*v[0]+v[1]*v[1]+v[2]*v[2]);
    if n > 0.000001 { for k in 3 { v[k] /= n; } }
    else { v[0] = 0.0; v[1] = 1.0; v[2] = 0.0; }
}

fn bake_projection(t: BakeTriangle&) -> i64 {
    var axis: i64 = 0;
    var n: f32[3] = [0.0;3];
    for i in 3 {
        n[i] = t.normal[i]+t.normal[i+3]+t.normal[i+6];
        if abs(n[i]) > abs(n[axis]) { axis = i; }
    }
    let sign: f32 = if n[axis] < 0.0 { -1.0 } else { 1.0 };
    for i in 3 {
        let p = t.pos[i*3..i*3+3];
        t.uv[i*2] = if axis == 0 { -sign*p[2] } else if axis == 2 { sign*p[0] } else { p[0] };
        t.uv[i*2+1] = if axis == 1 { -sign*p[2] } else { p[1] };
    }
    return axis*2 + (if sign < 0.0 { 1 } else { 0 });
}

fn bake_root(tris: BakeTriangle[:], index: i64) -> i64 {
    var i = index;
    while i != tris[i].chart {
        tris[i].chart = tris[tris[i].chart].chart;
        i = tris[i].chart;
    }
    return i;
}

fn bake_corner_less(a: BakeCorner, b: BakeCorner) -> bool {
    if a.face != b.face { return a.face < b.face; }
    for k in 3 { if a.xyz[k] != b.xyz[k] { return a.xyz[k] < b.xyz[k]; } }
    return a.triangle < b.triangle;
}

// Union triangles sharing a millimetre-quantized vertex and projection.
// Keep the earliest triangle as the root so equal-height charts stay in
// input order regardless of the order in which the vertices were joined.
fn bake_charts(tris: BakeTriangle[:], charts: BakeChart[>..]&) {
    var corners: BakeCorner[>..] = [];
    for &t,i in tris {
        t.chart = i;
        let face = bake_projection(t);
        for j in 3 {
            var c = BakeCorner {face: face, triangle: i};
            for k in 3 { c.xyz[k] = bake_round(t.pos[j*3+k]*1000.0); }
            corners.push(c);
        }
    }
    sort(corners) { a,b => bake_corner_less(a,b) };
    for i in 1..corners.len {
        let a = corners[i-1];
        let b = corners[i];
        if a.face != b.face || a.xyz[..] != b.xyz[..] { continue; }
        let x = bake_root(tris,a.triangle);
        let y = bake_root(tris,b.triangle);
        tris[max(x,y)].chart = min(x,y);
    }
    for i in tris.len { tris[i].chart = bake_root(tris,i); }
    for &t,i in tris {
        if i == t.chart {
            t.chart = charts.len;
            charts.push(BakeChart {});
        } else { t.chart = tris[t.chart].chart; }
        var c = charts[t.chart];
        for j in 3 {
            c.u = min(c.u,t.uv[2*j]); c.v = min(c.v,t.uv[2*j+1]);
            c.w = max(c.w,t.uv[2*j]); c.h = max(c.h,t.uv[2*j+1]);
        }
        charts[t.chart] = c;
    }
}

struct BakeOrder { id: i64, height: f32, }

// A skyline at texel resolution. Only the leftmost column of each
// horizontal run is a candidate. Ties go to the leftmost placement.
fn bake_fit(charts: BakeChart[:], order: const BakeOrder[:], w: i64, h: i64,
            gutter: i64, density: f32) -> i64 {
    var skyline: i64[>..] = [];
    skyline.resize(w,0);
    var used: i64 = 0;
    for entry in order {
        let c = charts[entry.id];
        let dx = max(1.0,ceil(c.w*density));
        let dy = max(1.0,ceil(c.h*density));
        if dx > w as f32 || dy > h as f32 { return 0; }
        let cw = (dx as i64)+2*gutter;
        let ch = (dy as i64)+2*gutter;
        if cw > w || ch > h { return 0; }
        var bx: i64 = 0;
        var by = h;
        for x in w-cw+1 {
            if x > 0 && skyline[x] == skyline[x-1] { continue; }
            var y = skyline[x];
            for v in skyline[x..x+cw] {
                y = max(y,v);
                if y >= by { break; }
            }
            if y+ch <= h && y < by { bx = x; by = y; }
            if by == 0 { break; }
        }
        if by == h { return 0; }
        for k in bx..bx+cw { skyline[k] = by+ch; }
        charts[entry.id].x = bx+gutter;
        charts[entry.id].y = by+gutter;
        used += (cw-2*gutter)*(ch-2*gutter);
    }
    return used;
}

fn bake_pack(tris: BakeTriangle[:], w: i64, h: i64, gutter: i64) -> i64, f32 {
    var authored = true;
    for t in tris { if !t.authored { authored = false; break; } }
    if authored { return 1,1.0; }
    var charts: BakeChart[>..] = [];
    bake_charts(tris,charts);
    var order: BakeOrder[>..] = [];
    var area: f32 = 0.0;
    for &c,i in charts {
        c.w = max(c.w-c.u,0.0001);
        c.h = max(c.h-c.v,0.0001);
        area += c.w*c.h;
        order.push(BakeOrder {id: i, height: c.h});
    }
    sort(order) { a,b => a.height > b.height || (a.height == b.height && a.id < b.id) };
    let total = (w*h) as f32;
    var high = sqrt(total/max(area,0.0001))*2.0;
    var low: f32 = 0.01;
    var placed = false;
    for _ in 24 {
        let mid = 0.5*(low+high);
        if bake_fit(charts,order,w,h,gutter,mid) > 0 { low = mid; placed = true; }
        else { high = mid; }
    }
    if !placed { return 0,0.0; }
    let used = bake_fit(charts,order,w,h,gutter,low);
    let iw: f32 = 1.0/(w as f32);
    let ih: f32 = 1.0/(h as f32);
    for &t in tris {
        let c = charts[t.chart];
        for j in 3 {
            t.uv[2*j] = min(1.0,((c.x as f32)+(t.uv[2*j]-c.u)*low)*iw);
            t.uv[2*j+1] = min(1.0,((c.y as f32)+(t.uv[2*j+1]-c.v)*low)*ih);
        }
    }
    return charts.len,(used as f32)/total;
}

// Rasterize in strips to bound the staging memory independently of height.
fn bake_strip(tris: const BakeTriangle[:], w: i64, h: i64, first: i64, rows: i64,
              pos: f32[:], normal: f32[:]) {
    for &v in pos { v = 0.0; }
    for &v,i in normal { v = if i%4 == 1 { 1.0 } else { 0.0 }; }
    for t in tris {
        let x0 = t.uv[0]*(w as f32); let y0 = t.uv[1]*(h as f32);
        let x1 = t.uv[2]*(w as f32); let y1 = t.uv[3]*(h as f32);
        let x2 = t.uv[4]*(w as f32); let y2 = t.uv[5]*(h as f32);
        let denom = (y1-y2)*(x0-x2)+(x2-x1)*(y0-y2);
        if abs(denom) < 0.00000001 { continue; }
        let inv: f32 = 1.0/denom;
        let left = max(0,(floor(min(x0,min(x1,x2))) as i64)-1);
        let right = min(w,(ceil(max(x0,max(x1,x2))) as i64)+2);
        let top = max(first,(floor(min(y0,min(y1,y2))) as i64)-1);
        let bottom = min(first+rows,(ceil(max(y0,max(y1,y2))) as i64)+2);
        if left >= right || top >= bottom { continue; }
        for y in top..bottom {
            let py = (y as f32)+0.5;
            for x in left..right {
                let px = (x as f32)+0.5;
                let a = ((y1-y2)*(px-x2)+(x2-x1)*(py-y2))*inv;
                let b = ((y2-y0)*(px-x2)+(x0-x2)*(py-y2))*inv;
                let c: f32 = 1.0-a-b;
                if min(a,min(b,c)) < -0.05 { continue; }
                let sum = max(0.000001,max(a,0.0)+max(b,0.0)+max(c,0.0));
                let u = max(a,0.0)/sum; let v = max(b,0.0)/sum; let z = max(c,0.0)/sum;
                let at = ((y-first)*w+x)*4;
                for k in 3 {
                    pos[at+k] = t.pos[k]*u+t.pos[3+k]*v+t.pos[6+k]*z;
                    normal[at+k] = t.normal[k]*u+t.normal[3+k]*v+t.normal[6+k]*z;
                }
                pos[at+3] = 1.0;
                bake_unit(normal[at..at+3]);
            }
        }
    }
}
