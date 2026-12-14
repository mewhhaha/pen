import std;
import math;
import msdf_geometry;
import font_tables;
import font_variation;

fn tt_charmap(data: const u8[:]) -> const u8[:] {
    let table = tt_table(data,"cmap");
    var best: i64 = 0;
    var score: i64 = 0;
    for i in tt_u(table,2) {
        let rec = 4+8*i;
        if rec+8 > table.len { break; }
        let platform = tt_u(table,rec);
        let id = tt_u(table,rec+2);
        if platform != 0 && !(platform == 3 && (id == 1 || id == 10 || id == 0)) { continue; }
        let at = tt_long(table,rec+4);
        let fmt = tt_u(table,at);
        if fmt != 4 && fmt != 12 && fmt != 13 { continue; }
        let rank = (if fmt == 12 { 6 } else if fmt == 4 { 4 } else { 2 }) + (platform == 3) as i64;
        if rank > score { score = rank; best = at; }
    }
    if score == 0 { return table[..0]; }
    return table[best..];
}

fn tt_lookup(table: const u8[:],code: i64) -> i64 {
    let fmt = tt_u(table,0);
    if fmt == 4 {
        let n = tt_u(table,6)/2;
        if code >= 65535 || 16+8*n > table.len { return 0; }
        for j in n {
            if code > tt_u(table,14+2*j) { continue; }
            let start = tt_u(table,16+2*n+2*j);
            if code < start { return 0; }
            let delta = tt_i(table,16+4*n+2*j);
            let loc = 16+6*n+2*j;
            let offset = tt_u(table,loc);
            if offset == 0 { return (code+delta)&65535; }
            let id = tt_u(table,loc+offset+2*(code-start));
            return if id == 0 { 0 } else { (id+delta)&65535 };
        }
    } else if fmt == 12 || fmt == 13 {
        let n = tt_long(table,12);
        if 16+12*n > table.len { return 0; }
        for j in n {
            let i = 16+12*j;
            let start = tt_long(table,i);
            if code < start { break; }
            if code <= tt_long(table,i+4) {
                let base = tt_long(table,i+8);
                return if fmt == 13 { base } else { base+code-start };
            }
        }
    }
    return 0;
}

fn tt_simple(data: const u8[:],n: i64,out: TtOutline&) -> bool {
    if n == 0 { return true; }
    let base = out.points.len;
    if 12+2*n > data.len { return false; }
    var count: i64 = 0;
    for i in n {
        let end = tt_u(data,10+i*2)+1;
        if end <= count || base+end > 65536 { return false; }
        out.ends.push(base+end);
        count = end;
    }
    var pos = 12+2*n+tt_u(data,10+2*n);
    while out.points.len < base+count {
        if pos >= data.len { return false; }
        let flags = data[pos] as i64; pos += 1;
        var repeat: i64 = 1;
        if flags&8 != 0 {
            if pos >= data.len { return false; }
            repeat += data[pos]; pos += 1;
        }
        if out.points.len+repeat > base+count { return false; }
        for _ in repeat { out.points.push(TtPoint {p:mp(0.0,0.0),flags:flags}); }
    }
    for axis in 2 {
        var coord: i64 = 0;
        for &pt in out.points[base..] {
            let same = (pt.flags&(16<<axis)) != 0;
            if (pt.flags&(2<<axis)) != 0 {
                if pos >= data.len { return false; }
                let delta = data[pos] as i64; pos += 1;
                coord += if same { delta } else { -delta };
            } else if !same {
                if pos+2 > data.len { return false; }
                coord += tt_i(data,pos); pos += 2;
            }
            if axis == 0 { pt.p.x = coord as f64; } else { pt.p.y = coord as f64; }
        }
    }
    return true;
}

fn tt_advance(data: const u8[:],id: i64) -> f64,f64 {
    let n = tt_u(tt_table(data,"hhea"),34);
    let metrics = tt_table(data,"hmtx");
    let adv = tt_u(metrics,4*min(n-1,id));
    let lsb = tt_i(metrics,if id < n { 4*id+2 } else { 4*n+2*(id-n) });
    return adv as f64,lsb as f64;
}

recursive fn tt_read(data: const u8[:],id: i64,depth: i64,loc: TtLocation,out: TtOutline&) -> bool {
    if depth > 32 || out.components >= 4096 || id >= tt_u(tt_table(data,"maxp"),4) { return false; }
    out.components += 1;
    let loca = tt_table(data,"loca");
    let glyf = tt_table(data,"glyf");
    let wide = tt_u(tt_table(data,"head"),50) == 1;
    let size: i64 = if wide { 4 } else { 2 };
    let i = id*size;
    if i+2*size > loca.len { return false; }
    let at = if wide { tt_long(loca,i) } else { 2*tt_u(loca,i) };
    let end = if wide { tt_long(loca,i+4) } else { 2*tt_u(loca,i+2) };
    if at > end || end > glyf.len { return false; }
    let g = glyf[at..end];
    let adv,lsb = tt_advance(data,id);
    out.advance = adv;
    out.origin = tt_i(g,2)-lsb;
    if g.len != 0 && g.len < 10 { return false; }
    let contours = tt_i(g,0);
    let base = out.points.len;
    if contours >= 0 {
        if !tt_simple(g,contours,out) { return false; }
        if loc.coord == 0 { return true; }
        let count = out.points.len-base;
        var d: MsPoint[>..] = [];
        if !tt_variations(data,id,loc,out,base,count,true,d) { return false; }
        for &pt,j in out.points[base..] { pt.p = mp_add(pt.p,d[j]); }
        out.origin += d[count].x;
        out.advance += d[count+1].x-d[count].x;
        return true;
    }
    // A composite has one delta per component, then four phantom points.
    var component = out.offsets.len;
    if loc.coord != 0 {
        var cursor: i64 = 10;
        var count: i64 = 0;
        while true {
            let f = tt_u(g,cursor);
            cursor += if f&1 != 0 { 8 } else { 6 };
            if f&8 != 0 { cursor += 2; }
            else if f&64 != 0 { cursor += 4; }
            else if f&128 != 0 { cursor += 8; }
            count += 1;
            if cursor > g.len || count > 4096 { return false; }
            if f&32 == 0 { break; }
        }
        var offsets: MsPoint[>..] = [];
        if !tt_variations(data,id,loc,out,base,count,false,offsets) { return false; }
        out.offsets.append(offsets[..count]);
        out.origin += offsets[count].x;
        out.advance += offsets[count+1].x-offsets[count].x;
    }
    var pos: i64 = 10;
    while true {
        if pos+6 > g.len { return false; }
        let flags = tt_u(g,pos);
        let child = tt_u(g,pos+2);
        pos += 4;
        let xy = flags&2 != 0;
        var x = g[pos] as i64;
        var y = g[pos+1] as i64;
        if flags&1 != 0 {
            x = if xy { tt_i(g,pos) } else { tt_u(g,pos) };
            y = if xy { tt_i(g,pos+2) } else { tt_u(g,pos+2) };
            pos += 4;
        } else {
            if xy && x >= 128 { x -= 256; }
            if xy && y >= 128 { y -= 256; }
            pos += 2;
        }
        var a = 1.0; var b = 0.0; var c = 0.0; var d = 1.0;
        if flags&8 != 0 { a = tt_i(g,pos)/16384.0; d = a; pos += 2; }
        else if flags&64 != 0 { a = tt_i(g,pos)/16384.0; d = tt_i(g,pos+2)/16384.0; pos += 4; }
        else if flags&128 != 0 {
            a = tt_i(g,pos)/16384.0; b = tt_i(g,pos+2)/16384.0;
            c = tt_i(g,pos+4)/16384.0; d = tt_i(g,pos+6)/16384.0;
            pos += 8;
        }
        let start = out.points.len;
        let origin = out.origin; let width = out.advance;
        if pos > g.len || !tt_read(data,child,depth+1,loc,out) { return false; }
        if flags&512 == 0 { out.origin = origin; out.advance = width; }
        for &pt in out.points[start..] {
            let p = pt.p;
            pt.p = mp(floor(a*p.x+0.5)+floor(c*p.y+0.5),floor(b*p.x+0.5)+floor(d*p.y+0.5));
        }
        var offset = mp(x as f64,y as f64);
        if !xy {
            if base+x >= start || start+y >= out.points.len { return false; }
            offset = mp_sub(out.points[base+x].p,out.points[start+y].p);
        } else if flags&2048 != 0 && flags&4096 == 0 {
            offset.x *= sqrt(a*a+c*c); offset.y *= sqrt(b*b+d*d);
        }
        if xy && loc.coord != 0 { offset = mp_add(offset,out.offsets[component]); }
        component += 1;
        for &pt in out.points[start..] { pt.p = mp_add(pt.p,offset); }
        if flags&32 == 0 { break; }
    }
    return true;
}

fn tt_pixel(p: MsPoint,scale: f64,origin: f64) -> MsPoint {
    return mp((p.x-origin)*scale,-p.y*scale);
}

fn tt_contour(points: const TtPoint[:],scale: f64,origin: f64,edges: MsEdge[>..]&) {
    let first = points[0]; let last = points[points.len-1];
    var start = first.p;
    var from: i64 = 1;
    var end = points.len;
    if first.flags&1 == 0 {
        from = 0;
        if last.flags&1 != 0 { start = last.p; end -= 1; }
        else { start = mp_mix(first.p,last.p,0.5); }
    }
    var current = tt_pixel(start,scale,origin);
    var control = first.p;
    var pending = false;
    for j in end-from+1 {
        let i = j+from;
        let pt = if i == end { TtPoint {p:start,flags:1} } else { points[i] };
        let on = pt.flags&1 != 0;
        if on || pending {
            let vertex = if on { pt.p } else { mp_mix(control,pt.p,0.5) };
            let next = tt_pixel(vertex,scale,origin);
            let mid = if pending { tt_pixel(control,scale,origin) } else { next };
            if current.x != next.x || current.y != next.y || current.x != mid.x || current.y != mid.y {
                if pending { edges.push(ms_quad(current,mid,next)); } else { edges.push(ms_line(current,next)); }
            }
            current = next;
        }
        control = pt.p; pending = !on;
    }
}
