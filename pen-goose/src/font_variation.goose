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
        // Map in 16.16 units first. Rounding the normalized coordinate to
        // 2.14 before avar interpolation changes glyphs near a breakpoint.
        let lo = tt_i(axes,p+4)*65536+tt_u(axes,p+6);
        let mid = tt_i(axes,p+8)*65536+tt_u(axes,p+10);
        let hi = tt_i(axes,p+12)*65536+tt_u(axes,p+14);
        let value = floor(min(hi as f64,max(lo as f64,(weight as f64)*65536.0))+0.5) as! i64;
        var coord: i64 = 0;
        if value > mid { coord = ((value-mid)*65536+(hi-mid)/2)/(hi-mid); }
        if value < mid { coord = -(((mid-value)*65536+(mid-lo)/2)/(mid-lo)); }
        let avar = tt_table(data,"avar");
        var at: i64 = 8;
        if tt_u(avar,6) > i {
            for _ in i { at += 2+4*tt_u(avar,at); }
            let n = tt_u(avar,at); at += 2;
            if n > 0 && at+n*4 <= avar.len {
                var j: i64 = 0;
                while j+1 < n && coord > 4*tt_i(avar,at+4*j) { j += 1; }
                let k = at+4*j;
                let b = 4*tt_i(avar,k); let to = 4*tt_i(avar,k+2);
                if j == 0 || coord >= b { coord += to-b; }
                else {
                    let a = 4*tt_i(avar,k-4); let from = 4*tt_i(avar,k-2);
                    let step = (abs(to-from)*(coord-a)+(b-a)/2)/(b-a);
                    coord = from+(if to >= from { step } else { -step });
                }
            }
        }
        coord = (coord+2)>>2;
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
    // IUP interpolates between the moved coordinates. Round the slope
    // to 16.16 before applying it, as in the unscaled outline reader.
    let slope = ((b+db)-(a+da))/(b-a);
    let fixed = floor(abs(slope)*65536.0+0.5)/65536.0;
    let scale = if slope < 0.0 { -fixed } else { fixed };
    // Anchor each axis at the lower coordinate regardless of path direction.
    if b < a { return b+db+(value-b)*scale-value; }
    return a+da+(value-a)*scale-value;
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
    for &p in d { p = mp_mul(p,scale); }
    if ids.len != 0 && simple { tt_interpolate(out,base,ids,d); }
    for &p,i in d { total[i] = mp_add(total[i],p); }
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

// ItemVariationStore uses triangular supports in 2.14 design coordinates.
// Accumulate the weighted row in 16.16 and round once per metric.
fn tt_region(regions: const u8[:],idx: i64,loc: TtLocation) -> i64 {
    let axes = tt_u(regions,0);
    let at = 4+idx*axes*6;
    if idx >= tt_u(regions,2) || at+axes*6 > regions.len { return -1; }
    var factor: i64 = 65536;
    for axis in axes {
        let p = at+axis*6;
        let mid = tt_i(regions,p+2);
        let x = if axis == loc.axis { loc.coord } else { 0 };
        if mid == 0 || x == mid { continue; }
        let a = tt_i(regions,p); let b = tt_i(regions,p+4);
        if a > mid || mid > b || (a < 0 && b > 0) { continue; }
        if x <= a || x >= b { return 0; }
        let edge = if x < mid { a } else { b };
        let span = abs(mid-edge);
        factor = (factor*abs(x-edge)+span/2)/span;
    }
    return factor;
}

fn tt_item_delta(table: const u8[:],base: i64,outer: i64,inner: i64,loc: TtLocation) -> i64 {
    if base == 0 || base+8 > table.len { return 0; }
    let store = table[base..];
    if tt_u(store,0) != 1 || outer >= tt_u(store,6) || 12+4*outer > store.len { return 0; }
    let regions = tt_long(store,2);
    let at = tt_long(store,8+4*outer);
    if regions+4 > store.len || at+6 > store.len || inner >= tt_u(store,at) { return 0; }
    let flags = tt_u(store,at+2);
    let words = flags&32767;
    let count = tt_u(store,at+4);
    let unit: i64 = if flags&32768 != 0 { 2 } else { 1 };
    let stride = (words+count)*unit;
    var cursor = at+6+2*count+inner*stride;
    if words > count || cursor+stride > store.len { return 0; }
    var sum: i64 = 0;
    for j in count {
        let factor = tt_region(store[regions..],tt_u(store,at+6+2*j),loc);
        if factor < 0 { return 0; }
        let size = if j < words { unit*2 } else { unit };
        var delta: i64 = 0;
        if size == 4 { delta = tt_i(store,cursor)*65536+tt_u(store,cursor+2); }
        else if size == 2 { delta = tt_i(store,cursor); }
        else { delta = store[cursor]; if delta >= 128 { delta -= 256; } }
        sum += delta*factor;
        cursor += size;
    }
    return (sum+32768)>>16;
}

// Absent maps use the glyph id directly. A short map repeats its last
// entry for the remaining glyphs, including composites and blank glyphs.
fn tt_hvar(table: const u8[:],id: i64,loc: TtLocation) -> i64 {
    let at = tt_long(table,8);
    let store = tt_long(table,4);
    if at == 0 { return tt_item_delta(table,store,0,id,loc); }
    if at+4 > table.len || table[at] > 1 { return 0; }
    let long_count = table[at] == 1;
    let count = if long_count { tt_long(table,at+2) } else { tt_u(table,at+2) };
    if count == 0 { return tt_item_delta(table,store,0,id,loc); }
    let format = table[at+1] as i64;
    let width = ((format>>4)&3)+1;
    let bits = (format&15)+1;
    let pos = at+(if long_count { 6 } else { 4 })+width*min(count-1,id);
    if pos+width > table.len { return 0; }
    var entry: i64 = 0;
    for i in width { entry = entry*256+table[pos+i]; }
    return tt_item_delta(table,store,entry>>bits,entry&((1<<bits)-1),loc);
}

fn tt_mvar(table: const u8[:],tag: const u8[:],loc: TtLocation) -> i64 {
    let stride = tt_u(table,6);
    if stride < 8 { return 0; }
    for i in tt_u(table,8) {
        let p = 12+i*stride;
        if p+8 > table.len { break; }
        if table[p..p+4] == tag {
            return tt_item_delta(table,tt_u(table,10),tt_u(table,p+4),tt_u(table,p+6),loc);
        }
    }
    return 0;
}
