// Quadratic and cubic outlines and signed point distances, following pen-texture/msdf.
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
    a: MsPoint, b: MsPoint, c: MsPoint, curved: bool = false,
    second: MsPoint = mp(0.0,0.0), cubic: bool = false,
    mask: i64 = 7,
    low: MsPoint = mp(0.0,0.0), high: MsPoint = mp(0.0,0.0),
}

fn ms_line(a: MsPoint,b: MsPoint) -> MsEdge { return MsEdge {a:a,b:b,c:b}; }
fn ms_quad(a: MsPoint,b: MsPoint,c: MsPoint) -> MsEdge { return MsEdge {a:a,b:b,c:c,curved:true}; }

fn ms_bezier(a: MsPoint,b: MsPoint,second: MsPoint,c: MsPoint) -> MsEdge {
    return MsEdge {a:a,b:b,second:second,c:c,curved:true,cubic:true};
}

fn ms_eval(e: const MsEdge&,t: f64) -> MsPoint {
    let p = mp_mix(e.a,e.b,t);
    if !e.curved { return p; }
    if !e.cubic { return mp_mix(p,mp_mix(e.b,e.c,t),t); }
    let q = mp_mix(e.b,e.second,t);
    return mp_mix(mp_mix(p,q,t),mp_mix(q,mp_mix(e.second,e.c,t),t),t);
}

fn ms_dir(e: const MsEdge&,end: bool) -> MsPoint {
    if e.curved {
        let right = if e.cubic { e.second } else { e.b };
        let v = if end { mp_sub(e.c,right) } else { mp_sub(e.b,e.a) };
        if v.x != 0.0 || v.y != 0.0 { return v; }
        if e.cubic { return if end { mp_sub(e.c,e.b) } else { mp_sub(e.second,e.a) }; }
    }
    return mp_sub(e.c,e.a);
}

fn ms_split(e: const MsEdge&,t: f64) -> MsEdge,MsEdge {
    let p = ms_eval(e,t);
    if !e.curved { return ms_line(e.a,p),ms_line(p,e.c); }
    if e.cubic {
        let u = mp_mix(e.a,e.b,t); let v = mp_mix(e.b,e.second,t); let w = mp_mix(e.second,e.c,t);
        return ms_bezier(e.a,u,mp_mix(u,v,t),p),ms_bezier(p,mp_mix(v,w,t),w,e.c);
    }
    return ms_quad(e.a,mp_mix(e.a,e.b,t),p),ms_quad(p,mp_mix(e.b,e.c,t),e.c);
}

// Interior extrema partition a Bezier into monotone scanline intervals.
fn ms_turns(e: const MsEdge&,vertical: bool,roots: f64[:]) -> i64 {
    let a = if vertical { e.a.y } else { e.a.x };
    let b = if vertical { e.b.y } else { e.b.x };
    let c = if vertical { e.c.y } else { e.c.x };
    if !e.cubic {
        let bend = a-2.0*b+c;
        if bend == 0.0 { return 0; }
        roots[0] = (a-b)/bend;
        return if roots[0] > 0.0 && roots[0] < 1.0 { 1 } else { 0 };
    }
    let d = if vertical { e.second.y } else { e.second.x };
    let u = b-a; let v = d-b; let w = c-d;
    let n = ms_quadratic(u-2.0*v+w,2.0*(v-u),u,roots);
    var count: i64 = 0;
    for i in n {
        let t = roots[i];
        if t > 0.0 && t < 1.0 && (count == 0 || roots[0] != t) {
            roots[count] = t;
            count += 1;
        }
    }
    if count == 2 && roots[0] > roots[1] {
        let tmp = roots[0]; roots[0] = roots[1]; roots[1] = tmp;
    }
    return count;
}

fn ms_bounds(e: const MsEdge&,lo: MsPoint&,hi: MsPoint&) {
    lo.x = min(lo.x,min(e.a.x,e.c.x)); lo.y = min(lo.y,min(e.a.y,e.c.y));
    hi.x = max(hi.x,max(e.a.x,e.c.x)); hi.y = max(hi.y,max(e.a.y,e.c.y));
    if !e.curved { return; }
    var roots: f64[2] = [0.0;2];
    for axis in 2 {
        let n = ms_turns(e,axis == 1,roots);
        for t in roots[..n] {
            let p = ms_eval(e,t);
            lo.x = min(lo.x,p.x); lo.y = min(lo.y,p.y);
            hi.x = max(hi.x,p.x); hi.y = max(hi.y,p.y);
        }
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

fn ms_offset(qa: MsPoint,ab: MsPoint,br: MsPoint,az: MsPoint,t: f64) -> MsPoint {
    return mp_add(mp_add(mp_add(qa,mp_mul(ab,3.0*t)),mp_mul(br,3.0*t*t)),mp_mul(az,t*t*t));
}
fn ms_tangent(ab: MsPoint,br: MsPoint,az: MsPoint,t: f64) -> MsPoint {
    return mp_add(mp_add(mp_mul(ab,3.0),mp_mul(br,6.0*t)),mp_mul(az,3.0*t*t));
}

fn ms_measure(e: const MsEdge&,p: MsPoint) -> MsHit {
    let qa = mp_sub(e.a,p); let qc = mp_sub(e.c,p);
    let ab = mp_sub(e.b,e.a);
    if !e.curved {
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
    if e.cubic {
        // Find stationary distances from five starting parameters. Keep
        // the nearer endpoint when Newton's method leaves the interval.
        let bc = mp_sub(e.second,e.b);
        let br = mp_sub(bc,ab);
        let az = mp_sub(mp_sub(mp_sub(e.c,e.second),bc),br);
        for seed in 5 {
            var u = seed/4.0;
            var offset = ms_offset(qa,ab,br,az,u);
            for _ in 4 {
                let v1 = ms_tangent(ab,br,az,u);
                let v2 = mp_add(mp_mul(br,6.0),mp_mul(az,6.0*u));
                let denom = mp_dot(v1,v1)+mp_dot(offset,v2);
                if denom == 0.0 { break; }
                u -= mp_dot(offset,v1)/denom;
                if !(u > 0.0 && u < 1.0) { break; }
                offset = ms_offset(qa,ab,br,az,u);
                let dist = mp_len(offset);
                if dist < abs(d) {
                    d = if mp_cross(ms_tangent(ab,br,az,u),offset)>0.0 { dist } else { -dist };
                    t = u;
                }
            }
        }
    } else {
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
