// Type 2 charstrings keep signed 16.16 coordinates across subroutine
// calls. Quantize only the points sent to the unhinted outline sink.
import std;
import cff;
import font_tables;
import font_variation;
import msdf_geometry;

struct CffPath {
    scale: f64, base: i64, start: i64, current: MsPoint = mp(0.0,0.0), first: MsPoint = mp(0.0,0.0),
    x: i64 = 0, y: i64 = 0, stems: i64 = 0,
    matrix: CffMatrix, rescale: i64 = 0,
    stack: i64[513] = [0;513], n: i64 = 0,
    remaining: i64 = 1000000, done: bool = false, composite: bool = false,
    locals: CffIndex = CffIndex {}, vs: i64, loc: TtLocation,
}

fn cff_unit(raw: i64) -> i64 {
    return (raw+(if raw < 0 { 31 } else { 32 }))>>16;
}

fn cff_shift(s: CffPath&,dx: i64,dy: i64) -> MsPoint {
    s.x += dx; s.y += dy;
    let x = cff_unit(s.x); let y = cff_unit(s.y);
    if s.matrix.units == 0 { return mp(x*s.scale,-y*s.scale); }
    let m = s.matrix.values;
    let a = cff_round(m[0]*x,65536)+cff_round(m[2]*y,65536)+m[4];
    let b = cff_round(m[1]*x,65536)+cff_round(m[3]*y,65536)+m[5];
    if s.rescale == 0 { return mp(a*s.scale,-b*s.scale); }
    return mp(cff_round(a*s.rescale,65536)*(s.scale/64.0),-cff_round(b*s.rescale,65536)*(s.scale/64.0));
}

fn cff_line(s: CffPath&,target: MsPoint,edges: MsEdge[>..]&) {
    if target.x != s.current.x || target.y != s.current.y {
        edges.push(ms_line(s.current,target));
    }
    s.current = target;
}

fn cff_close(s: CffPath&,edges: MsEdge[>..]&,ends: i64[>..]&) {
    if edges.len == s.start { return; }
    cff_line(s,s.first,edges);
    ends.push(edges.len-s.base);
    s.start = edges.len;
}

fn cff_curve(s: CffPath&,edges: MsEdge[>..]&,x1: i64,y1: i64,x2: i64,y2: i64,x3: i64,y3: i64) {
    let a = cff_shift(s,x1,y1);
    let b = cff_shift(s,x2,y2);
    let c = cff_shift(s,x3,y3);
    if s.current.x != a.x || s.current.y != a.y || a.x != b.x || a.y != b.y || b.x != c.x || b.y != c.y {
        edges.push(ms_bezier(s.current,a,b,c));
    }
    s.current = c;
}

fn cff_blend(data: const u8[:],p: i64,s: CffPath&) -> bool {
    if p <= 0 || p+10 > data.len || s.n == 0 { return false; }
    let store = data[p+2..];
    if s.vs < 0 || s.vs >= tt_u(store,6) || 12+s.vs*4 > store.len { return false; }
    let regions = tt_long(store,2);
    let row = tt_long(store,8+s.vs*4);
    let count = tt_u(store,row+4);
    if regions+4 > store.len || row+6+2*count > store.len { return false; }
    s.n -= 1;
    let n = s.stack[s.n]>>16;
    if n < 1 || n > s.n { return false; }
    let at = s.n-n*(count+1);
    if at < 0 { return false; }
    for j in count {
        let factor = tt_region(store[regions..],tt_u(store,row+6+2*j),s.loc);
        if factor < 0 { return false; }
        for i in n {
            let v = s.stack[at+n+i*count+j]*factor;
            s.stack[at+i] += (v+(if v < 0 {32767} else {32768}))>>16;
            if s.stack[at+i] < -2147483648 || s.stack[at+i] > 2147483647 { return false; }
        }
    }
    s.n = at+n;
    return true;
}

fn cff_draw(s: CffPath&,op: i64,edges: MsEdge[>..]&) -> bool {
    let n = s.n;
    let v = s.stack[..n];
    if op == 6 || op == 7 {
        var horizontal = op == 6;
        for value in v {
            let pt = if horizontal { cff_shift(s,value,0) } else { cff_shift(s,0,value) };
            cff_line(s,pt,edges);
            horizontal = !horizontal;
        }
    } else if op == 5 || op == 8 || op == 24 || op == 25 {
        // rlineto, rrcurveto, rcurveline and rlinecurve.
        if (op == 24 || op == 25) && n < 8 { return false; }
        var i: i64 = 0;
        while i < n {
            if op == 5 || (op == 24 && n-i == 2) || (op == 25 && n-i > 6) {
                if n-i < 2 { return false; }
                let pt = cff_shift(s,v[i],v[i+1]);
                cff_line(s,pt,edges);
                i += 2;
            } else {
                if n-i < 6 { return false; }
                cff_curve(s,edges,v[i],v[i+1],v[i+2],v[i+3],v[i+4],v[i+5]);
                i += 6;
            }
        }
    } else if op == 26 || op == 27 || op == 30 || op == 31 {
        // hh/vv use an optional first coordinate. hv/vh alternate axes
        // and can supply the otherwise implicit final coordinate.
        if n < 4 || n%4 > 1 { return false; }
        let alternate = op >= 30;
        var horizontal = op == 27 || op == 31;
        var i: i64 = if !alternate { n%4 } else { 0 };
        while n-i >= 4 {
            let first: i64 = if !alternate && i == 1 { v[0] } else { 0 };
            let last: i64 = if alternate && n-i == 5 { v[i+4] } else { 0 };
            let x = if horizontal { v[i] } else { first };
            let y = if horizontal { first } else { v[i] };
            if alternate { horizontal = !horizontal; }
            let dx = if horizontal { v[i+3] } else { last };
            let dy = if horizontal { last } else { v[i+3] };
            cff_curve(s,edges,x,y,v[i+1],v[i+2],dx,dy);
            i += 4;
        }
    } else if op == 1234 && n == 7 {
        cff_curve(s,edges,v[0],0,v[1],v[2],v[3],0);
        cff_curve(s,edges,v[4],0,v[5],-v[2],v[6],0);
    } else if op == 1235 && n == 13 {
        cff_curve(s,edges,v[0],v[1],v[2],v[3],v[4],v[5]);
        cff_curve(s,edges,v[6],v[7],v[8],v[9],v[10],v[11]);
    } else if op == 1236 && n == 9 {
        cff_curve(s,edges,v[0],v[1],v[2],v[3],v[4],0);
        cff_curve(s,edges,v[5],0,v[6],v[7],v[8],-v[1]-v[3]-v[7]);
    } else if op == 1237 && n == 11 {
        let dx = v[0]+v[2]+v[4]+v[6]+v[8];
        let dy = v[1]+v[3]+v[5]+v[7]+v[9];
        let x = if abs(dx)>abs(dy) { v[10] } else { -dx };
        let y = if abs(dx)>abs(dy) { -dy } else { v[10] };
        cff_curve(s,edges,v[0],v[1],v[2],v[3],v[4],v[5]);
        cff_curve(s,edges,v[6],v[7],v[8],v[9],x,y);
    } else { return false; }
    return true;
}

recursive fn cff_run(data: const u8[:],face: const CffFace&,start: i64,end: i64,depth: i64,
                     s: CffPath&,edges: MsEdge[>..]&,ends: i64[>..]&) -> bool {
    if depth > 10 || start == 0 { return false; }
    var p = start;
    while p < end && !s.done {
        if s.remaining == 0 || edges.len-s.base > 65536 { return false; }
        s.remaining -= 1;
        var op = data[p] as i64; p += 1;
        if op == 28 || op >= 32 {
            if s.n == s.stack.len { return false; }
            if op == 255 {
                if p+4 > end { return false; }
                s.stack[s.n] = tt_i(data,p)*65536+tt_u(data,p+2); p += 4;
            } else {
                s.stack[s.n] = cff_integer(data,p,op)*65536;
                if p > end { return false; }
            }
            s.n += 1;
            continue;
        }
        if op == 12 {
            if p == end { return false; }
            op = 1200+(data[p] as i64); p += 1;
        }
        if op == 11 { return depth > 0; }
        if op == 14 {
            if s.n > 1 {
                if face.v2 || s.composite || (s.n != 4 && s.n != 5) { return false; }
                s.composite = true;
                let x = s.x; let y = s.y;
                let dx = s.stack[s.n-4]; let dy = s.stack[s.n-3];
                let base = cff_component(data,face,s.stack[s.n-2]>>16);
                let accent = cff_component(data,face,s.stack[s.n-1]>>16);
                // Contour order affects edge coloring. Emit the accent first.
                for part in 2 {
                    cff_close(s,edges,ends);
                    s.done = false; s.n = 0; s.stems = 0;
                    s.x = if part == 0 { dx } else { x };
                    s.y = if part == 0 { dy } else { y };
                    let a,b = cff_range(data,face.chars,if part == 0 { accent } else { base });
                    if !cff_run(data,face,a,b,depth+1,s,edges,ends) { return false; }
                }
            }
            s.done = true;
            return true;
        }
        if op == 10 || op == 29 {
            if s.n == 0 { return false; }
            let index = if op == 10 { s.locals } else { face.globals };
            let bias: i64 = if index.count < 1240 { 107 } else if index.count < 33900 { 1131 } else { 32768 };
            s.n -= 1;
            let a,b = cff_range(data,index,(s.stack[s.n]>>16)+bias);
            if !cff_run(data,face,a,b,depth+1,s,edges,ends) { return false; }
            continue;
        }
        if face.v2 && op == 16 {
            if !cff_blend(data,face.top.store,s) { return false; }
            continue;
        }
        if face.v2 && op == 15 {
            if s.n != 1 { return false; }
            s.vs = s.stack[0]>>16;
        } else if op == 1 || op == 3 || op == 18 || op == 23 || op == 19 || op == 20 {
            // An optional width precedes the first pair of stem operands.
            // Hint masks contain raw bytes, not charstring operators.
            s.stems += s.n/2;
            if op == 19 || op == 20 {
                p += (s.stems+7)/8;
                if p > end { return false; }
            }
        } else if op == 4 || op == 21 || op == 22 {
            let count: i64 = if op == 21 { 2 } else { 1 };
            if s.n < count || s.n > count+1 { return false; }
            cff_close(s,edges,ends);
            let x: i64 = if op == 4 { 0 } else { s.stack[s.n-count] };
            let y: i64 = if op == 22 { 0 } else { s.stack[s.n-1] };
            let target = cff_shift(s,x,y);
            s.first = target;
            s.current = target;
        } else if op != 1200 && !cff_draw(s,op,edges) { return false; }
        s.n = 0;
    }
    return true;
}

fn cff_outline(data: const u8[:],face: const CffFace&,id: i64,scale: f64,units: i64,loc: TtLocation,
               edges: MsEdge[>..]&,ends: i64[>..]&) -> bool {
    var dict = CffDict {};
    if !cff_private(data,face,id,dict) { return false; }
    var s = CffPath {scale:scale,base:edges.len,start:edges.len,loc:loc,vs:dict.vs,matrix:dict.matrix};
    if dict.matrix.units > 0 && dict.matrix.units != units {
        s.rescale = cff_round(units*64*65536,dict.matrix.units);
    }
    if dict.subrs != 0 { s.locals = cff_index(data,dict.subrs,face.v2); }
    let a,b = cff_range(data,face.chars,id);
    if !cff_run(data,face,a,b,0,s,edges,ends) { return false; }
    cff_close(s,edges,ends);
    return true;
}
