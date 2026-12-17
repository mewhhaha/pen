// Error correction for filtered MSDF samples. A median selected after
// interpolation can introduce a false edge between otherwise valid texels.
// Protect the original edges, then check doubtful cases against the outline.
import std;
import math;
import msdf_geometry;
import msdf_field;

const MS_PROTECT: u8 = 1;
const MS_ERROR: u8 = 2;
const MS_RATIO: f64 = 10.0/9.0;
const MS_DIAGONAL: f64 = 1.4142135623730951;

fn ms_lerp(a: MsPixel,b: MsPixel,t: f64) -> MsPixel {
    var p = MsPixel {};
    for k in 3 { p.v[k] = (1.0-t)*a.v[k]+t*b.v[k]; }
    return p;
}

fn ms_protect_pair(field: const MsPixel[:],stencil: u8[:],i: i64,j: i64,radius: f64) {
    let a = field[i]; let b = field[j];
    let am = ms_med(a); let bm = ms_med(b);
    if abs(am)+abs(bm) >= radius { return; }
    for k in 3 {
        if a.v[k] == b.v[k] { continue; }
        let t = a.v[k]/(a.v[k]-b.v[k]);
        if t <= 0.0 || t >= 1.0 { continue; }
        let p = ms_lerp(a,b,t);
        if ms_med(p) == p.v[k] {
            if a.v[k] != am { stencil[i] |= MS_PROTECT; }
            if b.v[k] != bm { stencil[j] |= MS_PROTECT; }
        }
    }
}

fn ms_protect(shape: const MsShape&,field: const MsPixel[:],stencil: u8[:],w: i64,h: i64) {
    for &c in shape.contours {
        var prev = shape.edges[c.end-1].mask;
        for &e in shape.edges[c.start..c.end] {
            let common = prev&e.mask;
            prev = e.mask;
            if (common&(common-1)) != 0 { continue; }
            let left = floor(e.a.x-0.5) as! i64; let top = floor(e.a.y-0.5) as! i64;
            for k in 4 {
                let x = left+k%2; let y = top+k/2;
                if x >= 0 && x < w && y >= 0 && y < h { stencil[y*w+x] |= MS_PROTECT; }
            }
        }
    }
    for y in h {
        for x in w {
            let i = y*w+x;
            if x+1 < w { ms_protect_pair(field,stencil,i,i+1,1.001); }
            if y+1 < h { ms_protect_pair(field,stencil,i,i+w,1.001); }
            if x+1 < w && y+1 < h {
                ms_protect_pair(field,stencil,i,i+w+1,1.001*MS_DIAGONAL);
                ms_protect_pair(field,stencil,i+1,i+w,1.001*MS_DIAGONAL);
            }
        }
    }
}

fn ms_candidate(field: const MsPixel[:],w: i64,h: i64,x: i64,y: i64,protect: bool) -> bool {
    let positive = ms_med(field[y*w+x]) > 0.0;
    var one_side = true;
    var above: i64 = 0; var below: i64 = 0;
    for dy in 3 {
        let v = y+dy-1;
        if v < 0 || v >= h { continue; }
        for dx in 3 {
            let u = x+dx-1;
            if u < 0 || u >= w { continue; }
            let p = field[v*w+u];
            for i in 3 {
                let j = (i+1)%3;
                if p.v[j] > p.v[i] { above |= 1<<i; }
                if p.v[j] < p.v[i] { below |= 1<<i; }
                if (positive && p.v[i] <= 0.0) || (!positive && p.v[i] >= 0.0) { one_side = false; }
            }
        }
    }
    return (above&below) != 0 && !(protect && one_side);
}

fn ms_range(protect: bool,span: f64,a: f64,b: f64,t: f64,am: f64,bm: f64,m: f64) -> i64 {
    let crosses = (am > 0.0 && bm > 0.0 && m <= 0.0) || (am < 0.0 && bm < 0.0 && m >= 0.0);
    if !crosses && (protect || ms_median(am,bm,m) == m) { return 0; }
    let da = (t-a)*span;
    let db = (b-t)*span;
    if m >= am-da && m <= am+da && m >= bm-db && m <= bm+db { return 1; }
    return 3;
}

fn ms_improves(shape: MsShape&,field: const MsPixel[:],w: i64,x: i64,y: i64,
               dx: i64,dy: i64,t: f64) -> bool {
    let offset = mp(dx*t,dy*t);
    let at = mp(x+0.5+offset.x,y+0.5+offset.y);
    let u = at.x-0.5; let v = at.y-0.5;
    let l = floor(u) as! i64; let top = floor(v) as! i64;
    let r = min(l+1,w-1); let b = min(top+1,field.len/w-1);
    let old = ms_lerp(ms_lerp(field[top*w+l],field[top*w+r],u-l),ms_lerp(field[b*w+l],field[b*w+r],u-l),v-top);
    let weight = (1.0-abs(offset.x))*(1.0-abs(offset.y));
    let p = field[y*w+x];
    var next = old;
    for k in 3 { next.v[k] += weight*(ms_med(p)-p.v[k]); }
    let sample = ms_sample(shape,at,true);
    var hits: MsCrossing[>..] = [];
    ms_crossings(shape.edges,at.y,hits);
    let reference = if ms_inside(hits,at.x) { abs(sample.v[3]) } else { -abs(sample.v[3]) };
    return MS_RATIO*abs(ms_med(next)-reference) < abs(ms_med(old)-reference);
}

fn ms_diag(a: MsPixel,l: MsPixel,q: MsPixel,t: f64) -> f64 {
    var p = MsPixel {};
    for k in 3 { p.v[k] = t*(t*q.v[k]+l.v[k])+a.v[k]; }
    return ms_med(p);
}

fn ms_artifact(shape: MsShape&,field: const MsPixel[:],w: i64,x: i64,y: i64,
               dx: i64,dy: i64,protect: bool,exact: bool) -> bool {
    let index = y*w+x;
    let a = field[index]; let d = field[index+dy*w+dx];
    let am = ms_med(a); let dm = ms_med(d);
    if abs(am) < abs(dm) { return false; }
    let diagonal = dx != 0 && dy != 0;
    let span = if diagonal { MS_RATIO*MS_DIAGONAL } else { MS_RATIO };
    let b = field[index+dx]; let c = field[index+dy*w];
    var l = MsPixel {}; var q = MsPixel {};
    if diagonal {
        for k in 3 {
            let abc = a.v[k]-b.v[k]-c.v[k];
            l.v[k] = -a.v[k]-abc;
            q.v[k] = d.v[k]+abc;
        }
    }
    for i in 3 {
        let j = (i+1)%3;
        let da = a.v[j]-a.v[i]; let dd = d.v[j]-d.v[i];
        var roots: f64[2] = [0.0;2];
        var n: i64 = 1;
        if diagonal {
            let dbc = b.v[j]-b.v[i]+c.v[j]-c.v[i];
            n = ms_quadratic(dd-dbc+da,dbc-da-da,da,roots);
        } else {
            if da == dd { continue; }
            roots[0] = da/(da-dd);
        }
        for t in roots[..n] {
            if t <= 0.01 || t >= 0.99 { continue; }
            let m = if diagonal { ms_diag(a,l,q,t) } else { ms_med(ms_lerp(a,d,t)) };
            var flags = ms_range(protect,span,0.0,1.0,t,am,dm,m);
            if diagonal {
                for side in 2 {
                    let k = if side == 0 { i } else { j };
                    if q.v[k] == 0.0 { continue; }
                    let e = -0.5*l.v[k]/q.v[k];
                    if e <= 0.0 || e >= 1.0 { continue; }
                    let em = ms_diag(a,l,q,e);
                    if e > t { flags |= ms_range(protect,span,0.0,e,t,am,em,m); }
                    else { flags |= ms_range(protect,span,e,1.0,t,em,dm,m); }
                }
            }
            if flags > 1 || (flags == 1 && exact && ms_improves(shape,field,w,x,y,dx,dy,t)) { return true; }
        }
    }
    return false;
}

fn ms_correct(shape: MsShape&,field: MsPixel[:],w: i64,h: i64) {
    var stencil: u8[>..] = [];
    stencil.resize(field.len,0);
    ms_protect(shape,field,stencil,w,h);
    let sx: i64[8] = [-1,0,1,0,-1,1,-1,1];
    let sy: i64[8] = [0,-1,0,1,-1,-1,1,1];
    for pass in 2 {
        for &flags,i in stencil {
            if flags&MS_ERROR != 0 { continue; }
            let x = i%w; let y = i/w;
            let protect = pass == 1 || flags&MS_PROTECT != 0;
            if !ms_candidate(field,w,h,x,y,protect) { continue; }
            for dx,j in sx {
                let dy = sy[j];
                if x+dx < 0 || x+dx >= w || y+dy < 0 || y+dy >= h { continue; }
                if ms_artifact(shape,field,w,x,y,dx,dy,protect,pass == 1) {
                    flags |= MS_ERROR; break;
                }
            }
        }
    }
    for flags,i in stencil {
        if flags&MS_ERROR != 0 {
            let m = ms_med(field[i]);
            for k in 3 { field[i].v[k] = m; }
        }
    }
}
