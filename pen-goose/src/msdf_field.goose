// Prepare the contours once, then resolve distances independently per
// contour so overlapping strokes do not introduce internal edges.
import std;
import msdf_geometry;

struct MsContour {
    start: i64, end: i64, winding: i64,
    hints: i64[3] = [-1;3],
    picks: MsHit[3] = [MsHit {};3],
    truth: MsHit = MsHit {},
}
root struct MsShape {
    edges: MsEdge[>..] = [],
    contours: MsContour[>..] = [],
}
struct MsPixel { v: f64[4] = [0.0;4] }

fn ms_area(edges: const MsEdge[:]) -> f64 {
    let last = edges[edges.len-1];
    var prev = if last.curved { ms_eval(last,0.875) } else { last.a };
    var area = 0.0;
    for &e in edges {
        let n: i64 = if e.curved { 8 } else { 1 };
        for i in n {
            let p = if i == 0 { e.a } else { ms_eval(e,i/8.0) };
            area += (p.x-prev.x)*(prev.y+p.y);
            prev = p;
        }
    }
    return area;
}

fn ms_thirds(e: MsEdge,out: MsEdge[>..]&) {
    let a,rest = ms_split(e,1.0/3.0);
    let b,c = ms_split(rest,0.5);
    out.push(a); out.push(b); out.push(c);
}

fn ms_rotate(mask: i64) -> i64 { return ((mask<<1)|(mask>>2))&7; }

fn ms_color(dst: MsShape&,edges: const MsEdge[:],initial: i64) -> i64 {
    var corners: i64[>..] = [];
    var prev = mp_norm(ms_dir(edges[edges.len-1],true));
    for &e,i in edges {
        let dir = mp_norm(ms_dir(e,false));
        if mp_dot(prev,dir) <= 0.0 || abs(mp_cross(prev,dir)) > 0.1411200080598672 {
            corners.push(i);
        }
        prev = mp_norm(ms_dir(e,true));
    }
    let start = dst.edges.len;
    let n = edges.len;
    let first = ms_rotate(initial);
    var mask = first;
    if corners.len == 1 {
        mask = ms_rotate(first);
        let colors: i64[3] = [first,7,mask];
        if n < 3 {
            for i in n { ms_thirds(edges[(corners[0]+i)%n],dst.edges); }
            for i in 3*n { dst.edges[start+i].mask = colors[i/n]; }
        } else {
            dst.edges.append(edges);
            for i in n {
                let t = 3.0+2.875*i/(n-1)-1.4375+0.5;
                let k: i64 = if t < 3.0 { 0 } else if t < 4.0 { 1 } else { 2 };
                dst.edges[start+(corners[0]+i)%n].mask = colors[k];
            }
        }
    } else {
        dst.edges.append(edges);
        let from = if corners.len == 0 { 0 } else { corners[0] };
        var spline: i64 = 1;
        for i in n {
            let j = (from+i)%n;
            if spline < corners.len && corners[spline] == j {
                spline += 1;
                let common = mask&first;
                if spline == corners.len && (common == 1 || common == 2 || common == 4) {
                    mask = common^7;
                } else { mask = ms_rotate(mask); }
            }
            dst.edges[start+j].mask = mask;
        }
    }
    let area = ms_area(edges);
    dst.contours.push(MsContour {start:start,end:dst.edges.len,winding:if area > 0.0 { 1 } else if area < 0.0 { -1 } else { 0 }});
    return mask;
}

fn ms_prepare(edges: MsEdge[:],ends: const i64[:],offset: MsPoint,dst: MsShape&) {
    var start: i64 = 0;
    var area = 0.0;
    for end in ends {
        for &e in edges[start..end] {
            e.a = mp_sub(e.a,offset); e.b = mp_sub(e.b,offset); e.c = mp_sub(e.c,offset);
            if e.cubic { e.second = mp_sub(e.second,offset); }
        }
        area += ms_area(edges[start..end]);
        start = end;
    }
    start = 0;
    var mask: i64 = 6;
    for end in ends {
        if area < 0.0 {
            for i in (end-start)/2 {
                let tmp = edges[start+i];
                edges[start+i] = edges[end-1-i]; edges[end-1-i] = tmp;
            }
            for &e in edges[start..end] {
                let tmp = e.a; e.a = e.c; e.c = tmp;
                if !e.curved { e.b = e.c; }
                if e.cubic { let ctrl = e.b; e.b = e.second; e.second = ctrl; }
            }
        }
        if end == start+1 {
            var parts: MsEdge[>..] = [];
            ms_thirds(edges[start],parts);
            mask = ms_color(dst,parts,mask);
        } else { mask = ms_color(dst,edges[start..end],mask); }
        start = end;
    }
    for &e in dst.edges {
        e.low = mp(min(e.a.x,min(e.b.x,e.c.x)),min(e.a.y,min(e.b.y,e.c.y)));
        e.high = mp(max(e.a.x,max(e.b.x,e.c.x)),max(e.a.y,max(e.b.y,e.c.y)));
        if e.cubic {
            e.low = mp(min(e.low.x,e.second.x),min(e.low.y,e.second.y));
            e.high = mp(max(e.high.x,e.second.x),max(e.high.y,e.second.y));
        }
    }
}

fn ms_better(a: MsHit,b: MsHit) -> bool {
    return ms_closer(a,b) || (!ms_closer(b,a) && a.index >= 0 && (b.index < 0 || a.index < b.index));
}

fn ms_test_edge(c: MsContour&,p: MsPoint,e: const MsEdge&,index: i64) {
    var found = ms_measure(e,p);
    found.index = index;
    for &pick,i in c.picks {
        if (e.mask&(1<<i)) != 0 && ms_better(found,pick) { pick = found; }
    }
}

// Test the previous pixel's nearest edges first. The distance to the
// control polygon's box then excludes most of the other Beziers.
fn ms_nearest(c: MsContour&,p: MsPoint,edges: const MsEdge[:],pseudo: bool) {
    c.truth = MsHit {};
    for &hit in c.picks { hit = MsHit {}; }
    for j,i in c.hints {
        if j >= 0 && (i == 0 || j != c.hints[0]) && (i < 2 || j != c.hints[1]) {
            ms_test_edge(c,p,edges[j],j);
        }
    }
    for &e,j in edges {
        if j == c.hints[0] || j == c.hints[1] || j == c.hints[2] { continue; }
        let dx = max(0.0,max(e.low.x-p.x,p.x-e.high.x));
        let dy = max(0.0,max(e.low.y-p.y,p.y-e.high.y));
        var bound = 0.0;
        for &pick,k in c.picks {
            if (e.mask&(1<<k)) != 0 { bound = max(bound,abs(pick.distance)); }
        }
        if dx*dx+dy*dy <= bound*bound { ms_test_edge(c,p,e,j); }
    }
    for &pick,k in c.picks {
        c.hints[k] = pick.index;
        if pick.index < 0 { continue; }
        pick.value = ms_pseudo(edges[pick.index],p,pick);
        if ms_better(pick,c.truth) { c.truth = pick; }
    }
    if !pseudo { c.truth.value = c.truth.distance; }
}

fn ms_median(a: f64,b: f64,c: f64) -> f64 { return max(min(a,b),min(max(a,b),c)); }
fn ms_med(t: MsPixel) -> f64 { return ms_median(t.v[0],t.v[1],t.v[2]); }

struct MsChoice { hits: MsHit[3] = [MsHit {};3] }
fn ms_resolve(c: const MsChoice&,multi: bool) -> f64 {
    if !multi { return c.hits[0].value; }
    return ms_median(c.hits[0].value,c.hits[1].value,c.hits[2].value);
}

fn ms_merge(into: MsChoice&,src: const MsChoice&,n: i64) {
    for k in n {
        if ms_closer(src.hits[k],into.hits[k]) { into.hits[k] = src.hits[k]; }
    }
}

fn ms_choice(c: const MsContour&,multi: bool) -> MsChoice {
    if multi { return MsChoice {hits:c.picks}; }
    return MsChoice {hits:[c.truth;3]};
}

fn ms_combine(contours: const MsContour[:],multi: bool) -> MsChoice {
    var shape = MsChoice {};
    var inner = MsChoice {};
    var outer = MsChoice {};
    let n: i64 = if multi { 3 } else { 1 };
    for &c in contours {
        let picks = ms_choice(c,multi);
        let d = ms_resolve(picks,multi);
        ms_merge(shape,picks,n);
        if c.winding > 0 && d >= 0.0 { ms_merge(inner,picks,n); }
        if c.winding < 0 && d <= 0.0 { ms_merge(outer,picks,n); }
    }
    let a = ms_resolve(inner,multi);
    let b = ms_resolve(outer,multi);
    let positive = a >= 0.0 && abs(a) <= abs(b);
    if !positive && !(b <= 0.0 && abs(b) < abs(a)) { return shape; }
    let wind: i64 = if positive { 1 } else { -1 };
    let limit = if positive { abs(b) } else { abs(a) };
    var best = if positive { inner } else { outer };
    for &c in contours {
        if c.winding != wind { continue; }
        let picks = ms_choice(c,multi);
        let d = ms_resolve(picks,multi);
        if abs(d) < limit && d*wind > ms_resolve(best,multi)*wind { best = picks; }
    }
    for &c in contours {
        if c.winding == wind { continue; }
        let picks = ms_choice(c,multi);
        let d = ms_resolve(picks,multi);
        let current = ms_resolve(best,multi);
        if d*current >= 0.0 && abs(d) < abs(current) { best = picks; }
    }
    if ms_resolve(best,multi) == ms_resolve(shape,multi) { return shape; }
    return best;
}

fn ms_sample(shape: MsShape&,p: MsPoint,pseudo: bool) -> MsPixel {
    for &c in shape.contours { ms_nearest(c,p,shape.edges[c.start..c.end],pseudo); }
    var out = MsPixel {};
    let truth = ms_combine(shape.contours,false);
    out.v[3] = truth.hits[0].value;
    if !pseudo {
        let rgb = ms_combine(shape.contours,true);
        let mid = ms_resolve(rgb,true);
        for &hit,k in rgb.hits { out.v[k] = if hit.index < 0 { mid } else { hit.value }; }
    }
    return out;
}

struct MsCrossing { x: f64, wind: i64 }
fn ms_crossings(edges: const MsEdge[:],y: f64,out: MsCrossing[>..]&) {
    out.clear();
    for &e in edges {
        if y < e.low.y || y >= e.high.y { continue; }
        if !e.curved {
            let x = e.a.x+(e.c.x-e.a.x)*((y-e.a.y)/(e.c.y-e.a.y));
            out.push(MsCrossing {x:x,wind:if e.c.y > e.a.y { 1 } else { -1 }});
            continue;
        }
        var ts: f64[4] = [0.0;4];
        let count = ms_turns(e,true,ts[1..3]);
        ts[count+1] = 1.0;
        var last = e.a.y;
        for i in count+1 {
            let a = last;
            let b = if i == count { e.c.y } else { ms_eval(e,ts[i+1]).y };
            last = b;
            if y < min(a,b) || y >= max(a,b) { continue; }
            var lo = ts[i]; var hi = ts[i+1];
            for _ in 48 {
                let mid = (lo+hi)*0.5;
                if (ms_eval(e,mid).y < y) == (b > a) { lo = mid; } else { hi = mid; }
            }
            out.push(MsCrossing {x:ms_eval(e,(lo+hi)*0.5).x,wind:if b > a { 1 } else { -1 }});
        }
    }
}

fn ms_inside(crossings: const MsCrossing[:],x: f64) -> bool {
    var wind: i64 = 0;
    for hit in crossings { if hit.x < x { wind += hit.wind; } }
    return wind != 0;
}

fn ms_flip(p: MsPixel&) { for k in 3 { p.v[k] = -p.v[k]; } }

fn ms_field(shape: MsShape&,w: i64,h: i64,field: MsPixel[>..]&) {
    var signs: i64[>..] = [];
    var hits: MsCrossing[>..] = [];
    for y in h {
        ms_crossings(shape.edges,y+0.5,hits);
        for x in w {
            let inside = ms_inside(hits,x+0.5);
            var pixel = ms_sample(shape,mp(x+0.5,y+0.5),false);
            let d = ms_med(pixel);
            if d == 0.0 { signs.push(0); }
            else if (d > 0.0) != inside { ms_flip(pixel); signs.push(-1); }
            else { signs.push(1); }
            pixel.v[3] = if inside { abs(pixel.v[3]) } else { -abs(pixel.v[3]) };
            field.push(pixel);
        }
    }
    for sign,i in signs {
        if sign != 0 { continue; }
        var votes: i64 = 0;
        if i%w != 0 { votes += signs[i-1]; }
        if i%w+1 < w { votes += signs[i+1]; }
        if i >= w { votes += signs[i-w]; }
        if i+w < signs.len { votes += signs[i+w]; }
        if votes < 0 { ms_flip(field[i]); }
    }
}
