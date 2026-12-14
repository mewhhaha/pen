// OpenType gvar tuples for a user-selected weight. Other axes remain
// at their defaults, so only tuples with a peak on wght alone contribute.
import std;
import math;
import msdf_geometry;
import font_tables;

struct TtLocation { axis: i64 = -1, coord: i64 = 0 }

fn tt_weight(data: const u8[:],weight: f32) -> TtLocation {
    let axes = tt_table(data,"fvar");
    let start = tt_u(axes,4);
    let stride = tt_u(axes,10);
    if stride < 20 { return TtLocation {}; }
    for i in tt_u(axes,8) {
        let p = start+i*stride;
        if p+20 > axes.len { break; }
        if axes[p..p+4] != "wght" { continue; }
        let lo = tt_i(axes,p+4)+tt_u(axes,p+6)/65536.0;
        let mid = tt_i(axes,p+8)+tt_u(axes,p+10)/65536.0;
        let hi = tt_i(axes,p+12)+tt_u(axes,p+14)/65536.0;
        let value = min(hi,max(lo,weight as f64));
        var fraction = 0.0;
        if value > mid { fraction = (value-mid)/(hi-mid); }
        if value < mid { fraction = (value-mid)/(mid-lo); }
        var coord = floor(fraction*16384.0+0.5) as! i64;
        let avar = tt_table(data,"avar");
        var at: i64 = 8;
        if tt_u(avar,6) > i {
            for _ in i { at += 2+4*tt_u(avar,at); }
            let n = tt_u(avar,at); at += 2;
            if n > 1 && at+n*4 <= avar.len {
                for j in n-1 {
                    let k = at+4*j;
                    let a = tt_i(avar,k); let b = tt_i(avar,k+4);
                    if coord < a || coord > b || a == b { continue; }
                    let from = tt_i(avar,k+2); let to = tt_i(avar,k+6);
                    coord = from+(floor((coord-a)*(to-from)/(b-a) as f64+0.5) as! i64);
                    break;
                }
            }
        }
        return TtLocation {axis:i,coord:coord};
    }
    return TtLocation {};
}

// Point runs are delta coded, beginning at point zero. A zero count
// denotes the complete set, including the four phantom metric points.
fn tt_indices(bytes: const u8[:],pos: i64&,count: i64,ids: i64[>..]&) -> bool {
    if pos >= bytes.len { return false; }
    var n = bytes[pos] as i64; pos += 1;
    if n&128 != 0 {
        if pos >= bytes.len { return false; }
        n = (n&127)*256+bytes[pos]; pos += 1;
    }
    if n > count { return false; }
    var id: i64 = 0;
    while ids.len < n {
        if pos >= bytes.len { return false; }
        let flags = bytes[pos] as i64; pos += 1;
        let len = (flags&127)+1;
        let step: i64 = if flags&128 != 0 { 2 } else { 1 };
        if ids.len+len > n || pos+step*len > bytes.len { return false; }
        for _ in len {
            id += if step == 2 { tt_u(bytes,pos) } else { bytes[pos] as i64 };
            if id >= count { return false; }
            ids.push(id); pos += step;
        }
    }
    return true;
}

fn tt_deltas(bytes: const u8[:],pos: i64&,ids: const i64[:],deltas: MsPoint[:],axis: i64) -> bool {
    let n = if ids.len == 0 { deltas.len } else { ids.len };
    var j: i64 = 0;
    while j < n {
        if pos >= bytes.len { return false; }
        let flags = bytes[pos] as i64; pos += 1;
        let len = (flags&63)+1;
        if j+len > n { return false; }
        if flags&128 != 0 { j += len; continue; }
        let wide = flags&64 != 0;
        for _ in len {
            if pos >= bytes.len { return false; }
            var value = bytes[pos] as i64;
            if wide { value = tt_i(bytes,pos); pos += 1; }
            else if value >= 128 { value -= 256; }
            pos += 1;
            let index = if ids.len == 0 { j } else { ids[j] };
            if axis == 0 { deltas[index].x = value as f64; }
            else { deltas[index].y = value as f64; }
            j += 1;
        }
    }
    return pos <= bytes.len;
}

fn tt_infer(value: f64,a: f64,b: f64,da: f64,db: f64) -> f64 {
    if a == b { return if da == db { da } else { 0.0 }; }
    if value <= min(a,b) { return if a < b { da } else { db }; }
    if value >= max(a,b) { return if a < b { db } else { da }; }
    return da+(value-a)*(db-da)/(b-a);
}

// Interpolate unreferenced points between successive explicit points on
// each contour. The last interval wraps back to the first explicit point.
fn tt_interpolate(out: const TtOutline&,base: i64,ids: const i64[:],d: MsPoint[:]) {
    var start: i64 = 0;
    var at: i64 = 0;
    for limit in out.ends {
        if limit <= base { continue; }
        let end = limit-base;
        let first = at;
        while at < ids.len && ids[at] < end { at += 1; }
        for k in at-first {
            let from = ids[first+k];
            let to = if first+k+1 == at { ids[first] } else { ids[first+k+1] };
            let a = out.points[base+from].p; let b = out.points[base+to].p;
            var i = from;
            while true {
                i += 1;
                if i == end { i = start; }
                if i == to { break; }
                let p = out.points[base+i].p;
                d[i] = mp(tt_infer(p.x,a.x,b.x,d[from].x,d[to].x),tt_infer(p.y,a.y,b.y,d[from].y,d[to].y));
            }
        }
        start = end;
    }
}

fn tt_tuple(bytes: const u8[:],pos: i64,ids: const i64[:],out: const TtOutline&,base: i64,
            simple: bool,scale: f64,total: MsPoint[:]) -> bool {
    var d: MsPoint[>..] = [];
    d.resize(total.len,mp(0.0,0.0));
    var cursor = pos;
    for axis in 2 { if !tt_deltas(bytes,cursor,ids,d,axis) { return false; } }
    if ids.len != 0 && simple { tt_interpolate(out,base,ids,d); }
    for &p,i in d { total[i] = mp_add(total[i],mp_mul(p,scale)); }
    return true;
}

fn tt_variations(data: const u8[:],id: i64,loc: TtLocation,out: const TtOutline&,base: i64,
                 count: i64,simple: bool,total: MsPoint[>..]&) -> bool {
    total.resize(count+4,mp(0.0,0.0));
    let gvar = tt_table(data,"gvar");
    if loc.coord == 0 || gvar.len == 0 { return true; }
    let axes = tt_u(gvar,4);
    let start = tt_long(gvar,16);
    let wide = tt_u(gvar,14)&1 != 0;
    let at = if wide { tt_long(gvar,20+4*id) } else { 2*tt_u(gvar,20+2*id) };
    let end = if wide { tt_long(gvar,24+4*id) } else { 2*tt_u(gvar,22+2*id) };
    if id >= tt_u(gvar,12) || loc.axis >= axes || end < at || start+end > gvar.len { return false; }
    if at == end { return true; }
    let bytes = gvar[start+at..start+end];
    let flags = tt_u(bytes,0);
    var pos = tt_u(bytes,2);
    var header: i64 = 4;
    var shared: i64[>..] = [];
    if flags&32768 != 0 && !tt_indices(bytes,pos,total.len,shared) { return false; }
    for _ in flags&4095 {
        let length = tt_u(bytes,header);
        let tag = tt_u(bytes,header+2); header += 4;
        var peak = tt_long(gvar,8)+(tag&4095)*axes*2;
        if tag&32768 != 0 { peak = start+at+header; header += 2*axes; }
        let region = header;
        if tag&16384 != 0 { header += 4*axes; }
        if header > tt_u(bytes,2) || pos+length > bytes.len || peak+2*axes > gvar.len { return false; }
        let run = bytes[pos..pos+length];
        pos += length;
        var active = true;
        for j in axes {
            if j != loc.axis && tt_i(gvar,peak+2*j) != 0 { active = false; break; }
        }
        if !active { continue; }
        let target = tt_i(gvar,peak+2*loc.axis);
        var scale = 1.0;
        if target != 0 && target != loc.coord {
            var lo = min(0,target); var hi = max(0,target);
            if tag&16384 != 0 {
                lo = tt_i(bytes,region+2*loc.axis); hi = tt_i(bytes,region+2*axes+2*loc.axis);
            }
            if loc.coord <= lo || loc.coord >= hi { continue; }
            let anchor = if loc.coord < target { lo } else { hi };
            scale = floor((loc.coord-anchor)*65536.0/(target-anchor)+0.5)/65536.0;
        }
        if tag&8192 != 0 {
            var ids: i64[>..] = [];
            var cursor: i64 = 0;
            if !tt_indices(run,cursor,total.len,ids) || !tt_tuple(run,cursor,ids,out,base,simple,scale,total) { return false; }
        } else if !tt_tuple(run,0,shared,out,base,simple,scale,total) { return false; }
    }
    for &p in total { p.x = floor(p.x+0.5); p.y = floor(p.y+0.5); }
    return true;
}
