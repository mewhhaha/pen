// Quadratic outlines and signed point distances, following pen-texture/msdf.
import std;
import math;
import binary;
import math_ext;

const MS_FAR: f64 = 1.0e240;

struct MsPoint { x: f64, y: f64 }
fn mp(x: f64,y: f64) -> MsPoint { return MsPoint {x:x,y:y}; }
fn mp_add(a: MsPoint,b: MsPoint) -> MsPoint { return mp(a.x+b.x,a.y+b.y); }
fn mp_sub(a: MsPoint,b: MsPoint) -> MsPoint { return mp(a.x-b.x,a.y-b.y); }
fn mp_mul(a: MsPoint,k: f64) -> MsPoint { return mp(a.x*k,a.y*k); }
fn mp_mix(a: MsPoint,b: MsPoint,t: f64) -> MsPoint { return mp_add(mp_mul(a,1.0-t),mp_mul(b,t)); }
fn mp_dot(a: MsPoint,b: MsPoint) -> f64 { return a.x*b.x+a.y*b.y; }
fn mp_cross(a: MsPoint,b: MsPoint) -> f64 { return a.x*b.y-a.y*b.x; }
fn mp_len(a: MsPoint) -> f64 { return sqrt(mp_dot(a,a)); }
fn mp_norm(a: MsPoint) -> MsPoint {
    let len = mp_len(a);
    if len == 0.0 { return mp(0.0,1.0); }
    return mp_mul(a,1.0/len);
}

struct MsEdge {
    a: MsPoint, b: MsPoint, c: MsPoint, quad: bool = false,
    mask: i64 = 7,
    low: MsPoint = mp(0.0,0.0), high: MsPoint = mp(0.0,0.0),
}

fn ms_line(a: MsPoint,b: MsPoint) -> MsEdge { return MsEdge {a:a,b:b,c:b}; }
fn ms_quad(a: MsPoint,b: MsPoint,c: MsPoint) -> MsEdge { return MsEdge {a:a,b:b,c:c,quad:true}; }

fn ms_eval(e: const MsEdge&,t: f64) -> MsPoint {
    let p = mp_mix(e.a,e.b,t);
    if !e.quad { return p; }
    return mp_mix(p,mp_mix(e.b,e.c,t),t);
}

fn ms_dir(e: const MsEdge&,end: bool) -> MsPoint {
    if e.quad {
        let v = if end { mp_sub(e.c,e.b) } else { mp_sub(e.b,e.a) };
        if v.x != 0.0 || v.y != 0.0 { return v; }
    }
    return mp_sub(e.c,e.a);
}

fn ms_split(e: const MsEdge&,t: f64) -> MsEdge,MsEdge {
    let p = ms_eval(e,t);
    if !e.quad { return ms_line(e.a,p),ms_line(p,e.c); }
    return ms_quad(e.a,mp_mix(e.a,e.b,t),p),ms_quad(p,mp_mix(e.b,e.c,t),e.c);
}

fn ms_turn(a: f64,b: f64,c: f64) -> f64 {
    let bend = a-2.0*b+c;
    if bend == 0.0 { return 0.0; }
    let t = (a-b)/bend;
    return if t > 0.0 && t < 1.0 { t } else { 0.0 };
}

fn ms_bounds(e: const MsEdge&,lo: MsPoint&,hi: MsPoint&) {
    lo.x = min(lo.x,min(e.a.x,e.c.x)); lo.y = min(lo.y,min(e.a.y,e.c.y));
    hi.x = max(hi.x,max(e.a.x,e.c.x)); hi.y = max(hi.y,max(e.a.y,e.c.y));
    if e.quad {
        let tx = ms_turn(e.a.x,e.b.x,e.c.x);
        let ty = ms_turn(e.a.y,e.b.y,e.c.y);
        let x = ms_eval(e,tx).x;
        let y = ms_eval(e,ty).y;
        lo.x = min(lo.x,x); lo.y = min(lo.y,y);
        hi.x = max(hi.x,x); hi.y = max(hi.y,y);
    }
}

fn ms_quadratic(a: f64,b: f64,c: f64,roots: f64[:]) -> i64 {
    if a == 0.0 || abs(b) > 1.0e12*abs(a) {
        if b == 0.0 { return 0; }
        roots[0] = -c/b;
        return 1;
    }
    let d = b*b-4.0*a*c;
    if d < 0.0 { return 0; }
    let r = sqrt(d);
    roots[0] = (-b+r)/(2.0*a);
    roots[1] = (-b-r)/(2.0*a);
    return if d == 0.0 { 1 } else { 2 };
}

// The last bit can move a stationary point just inside a curve endpoint
// and change the selected corner distance. Compute the residual with
// error-free products before the final Newton correction.
fn ms_product_error(a: f64,b: f64,product: f64) -> f64 {
    let a_split = 134217729.0*a;
    let b_split = 134217729.0*b;
    let ah = a_split-(a_split-a);
    let bh = b_split-(b_split-b);
    let al = a-ah;
    let bl = b-bh;
    return (((ah*bh-product)+ah*bl)+al*bh)+al*bl;
}

fn ms_cbrt(x: f64) -> f64 {
    if x == 0.0 { return 0.0; }
    var y = binary::f64_of_bits(binary::bits_of_f64(x)/3 + 0x2aa0000000000000);
    for _ in 5 { y = (2.0*y+x/(y*y))/3.0; }
    let sq = y*y;
    let cube = sq*y;
    let err = ms_product_error(y,y,sq)*y+ms_product_error(sq,y,cube);
    return y+((x-cube)-err)/(3.0*sq);
}

fn ms_cubic(lead: f64,b1: f64,c1: f64,d1: f64,roots: f64[:]) -> i64 {
    if lead == 0.0 || abs(b1/lead) >= 1.0e6 { return ms_quadratic(b1,c1,d1,roots); }
    let a = b1/lead; let b = c1/lead; let c = d1/lead;
    let q = (a*a-3.0*b)/9.0;
    let r = (a*(2.0*a*a-9.0*b)+27.0*c)/54.0;
    let q3 = q*q*q;
    if r*r < q3 {
        let t = atan2_pure(sqrt(q3-r*r),r);
        let scale = -2.0*sqrt(q);
        roots[0] = scale*cos_pure(t/3.0)-a/3.0;
        roots[1] = scale*cos_pure((t+2.0*PI)/3.0)-a/3.0;
        roots[2] = scale*cos_pure((t-2.0*PI)/3.0)-a/3.0;
        return 3;
    }
    var u = ms_cbrt(abs(r)+sqrt(r*r-q3));
    if r >= 0.0 { u = -u; }
    let v = if u == 0.0 { 0.0 } else { q/u };
    roots[0] = (u+v)-a/3.0;
    if u == v || abs(u-v) < 1.0e-12*abs(u+v) {
        roots[1] = -0.5*(u+v)-a/3.0;
        return 2;
    }
    return 1;
}

struct MsHit {
    distance: f64 = -MS_FAR,
    alignment: f64 = 0.0,
    t: f64 = 0.0,
    index: i64 = -1,
    value: f64 = -MS_FAR,
}

fn ms_closer(a: MsHit,b: MsHit) -> bool {
    return abs(a.distance) < abs(b.distance) ||
        (abs(a.distance) == abs(b.distance) && a.alignment < b.alignment);
}

fn ms_measure(e: const MsEdge&,p: MsPoint) -> MsHit {
    let qa = mp_sub(e.a,p); let qc = mp_sub(e.c,p);
    let ab = mp_sub(e.b,e.a);
    if !e.quad {
        let t = -mp_dot(qa,ab)/mp_dot(ab,ab);
        let eq = if t > 0.5 { qc } else { qa };
        let d = mp_len(eq);
        let cross = mp_cross(ab,qa);
        if t > 0.0 && t < 1.0 {
            let ortho = cross/mp_len(ab);
            if abs(ortho) < d { return MsHit {distance:ortho,t:t}; }
        }
        return MsHit {distance:if cross > 0.0 { d } else { -d },
                      alignment:abs(mp_dot(mp_norm(ab),mp_norm(eq))),t:t};
    }
    let end = mp_len(qc) < mp_len(qa);
    let v = if end { qc } else { qa };
    let dir = ms_dir(e,end);
    var d = mp_len(v);
    if mp_cross(dir,v) <= 0.0 { d = -d; }
    var t = (if end { 1.0 } else { 0.0 })-mp_dot(v,dir)/mp_dot(dir,dir);
    let br = mp_sub(mp_sub(e.c,e.b),ab);
    var roots: f64[3] = [0.0;3];
    let n = ms_cubic(mp_dot(br,br),3.0*mp_dot(ab,br),2.0*mp_dot(ab,ab)+mp_dot(qa,br),mp_dot(qa,ab),roots);
    for u in roots[..n] {
        if u <= 0.0 || u >= 1.0 { continue; }
        let offset = mp_add(mp_add(qa,mp_mul(ab,2.0*u)),mp_mul(br,u*u));
        let dist = mp_len(offset);
        if dist <= abs(d) {
            d = if mp_cross(mp_add(ab,mp_mul(br,u)),offset) > 0.0 { dist } else { -dist };
            t = u;
        }
    }
    var hit = MsHit {distance:d,t:t};
    if t < 0.0 || t > 1.0 {
        let off = if t < 0.0 { qa } else { qc };
        hit.alignment = abs(mp_dot(mp_norm(ms_dir(e,t > 1.0)),mp_norm(off)));
    }
    return hit;
}

fn ms_pseudo(e: const MsEdge&,p: MsPoint,hit: MsHit) -> f64 {
    if hit.t >= 0.0 && hit.t <= 1.0 { return hit.distance; }
    let end = hit.t > 1.0;
    let dir = mp_norm(ms_dir(e,end));
    let offset = mp_sub(p,if end { e.c } else { e.a });
    let dot = mp_dot(offset,dir);
    if (end && dot > 0.0) || (!end && dot < 0.0) {
        let d = mp_cross(offset,dir);
        if abs(d) <= abs(hit.distance) { return d; }
    }
    return hit.distance;
}
