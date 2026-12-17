// Deterministic MaxRects, best short side fit. Ties use the longer free
// side, then y and x, so the order of the free-space list is immaterial.
import std;

struct PixelRect {
    x: i64 = 0,
    y: i64 = 0,
    w: i64 = 0,
    h: i64 = 0,
}

struct PageCell {
    page: i64 = -1,
    rect: PixelRect = PixelRect {},
}

fn inside_rect(a: PixelRect, b: PixelRect) -> bool {
    return a.x >= b.x && a.y >= b.y && a.x+a.w <= b.x+b.w && a.y+a.h <= b.y+b.h;
}

fn split_free(free: PixelRect[>..]&, placed: PixelRect) {
    let end_x = placed.x+placed.w;
    let end_y = placed.y+placed.h;
    var left: PixelRect[>..] = [];
    for f in free {
        let right = f.x+f.w;
        let bottom = f.y+f.h;
        if placed.x >= right || placed.y >= bottom || end_x <= f.x || end_y <= f.y {
            left.push(f);
            continue;
        }
        if f.x < placed.x { left.push(PixelRect {f.x,f.y,placed.x-f.x,f.h}); }
        if right > end_x { left.push(PixelRect {end_x,f.y,right-end_x,f.h}); }
        if f.y < placed.y { left.push(PixelRect {f.x,f.y,f.w,placed.y-f.y}); }
        if bottom > end_y { left.push(PixelRect {f.x,end_y,f.w,bottom-end_y}); }
    }
    free.clear();
    for a,i in left {
        var inside = false;
        for b,j in left {
            if i != j && inside_rect(a,b) && (j < i || a.w != b.w || a.h != b.h) {
                inside = true;
                break;
            }
        }
        if !inside { free.push(a); }
    }
}

fn place_rect(free: PixelRect[>..]&, w: i64, h: i64) -> PixelRect {
    var best = PixelRect {};
    var short: i64 = 2147483647;
    var long: i64 = 2147483647;
    for f in free {
        if w > f.w || h > f.h { continue; }
        let a = min(f.w-w,f.h-h);
        let b = max(f.w-w,f.h-h);
        if a < short || (a == short && (b < long || (b == long &&
           (f.y < best.y || (f.y == best.y && f.x < best.x))))) {
            short = a;
            long = b;
            best = PixelRect {f.x,f.y,w,h};
        }
    }
    if best.w > 0 { split_free(free,best); }
    return best;
}

fn big_first(a: PixelRect, b: PixelRect, i: i64, j: i64) -> bool {
    let x = max(a.w,a.h);
    let y = max(b.w,b.h);
    return x > y || (x == y && (a.w*a.h > b.w*b.h || (a.w*a.h == b.w*b.h && i < j)));
}

fn small_first(a: PixelRect, b: PixelRect) -> bool {
    let x = abs(a.w-a.h);
    let y = abs(b.w-b.h);
    return a.w*a.h < b.w*b.h || (a.w*a.h == b.w*b.h && (x < y || (x == y && a.h < b.h)));
}

fn page_sizes(area: i64, limit: i64, candidates: PixelRect[>..]&) {
    var w: i64 = 1;
    while w <= limit {
        var h: i64 = 1;
        while h <= limit {
            if w*h >= area { candidates.push(PixelRect {0,0,w,h}); }
            h *= 2;
        }
        w *= 2;
    }
    sort(candidates) { a,b => small_first(a,b) };
    // When no single page fits, fill as much of the largest page as
    // possible and repeat with the remaining rectangles.
    candidates.push(PixelRect {0,0,limit,limit});
}

fn pack_rects(sizes: const PixelRect[:], limit: i64, tight: bool,
              pages: PixelRect[>..]&, cells: PageCell[>..]&) -> bool {
    if limit <= 0 || limit > 16384 { return false; }
    var order: i64[>..] = [];
    for s,i in sizes {
        if s.w < 1 || s.h < 1 || s.w > limit || s.h > limit { return false; }
        order.push(i);
    }
    sort(order) { i,j => big_first(sizes[i],sizes[j],i,j) };
    cells.resize(sizes.len,PageCell {});
    while order.len > 0 {
        var area: i64 = 0;
        for i in order { area += sizes[i].w*sizes[i].h; }
        var candidates: PixelRect[>..] = [];
        page_sizes(area,limit,candidates);
        for size,k in candidates {
            let partial = k+1 == candidates.len;
            var free: PixelRect[>..] = [size];
            var placed: PixelRect[>..] = [];
            for i in order {
                let r = place_rect(free,sizes[i].w,sizes[i].h);
                if r.w == 0 && !partial { break; }
                placed.push(r);
            }
            if placed.len != order.len { continue; }
            var right: i64 = 0;
            var bottom: i64 = 0;
            var remaining: i64 = 0;
            for r,j in placed {
                let index = order[j];
                if r.w == 0 {
                    order[remaining] = index;
                    remaining += 1;
                } else {
                    right = max(right,r.x+r.w);
                    bottom = max(bottom,r.y+r.h);
                    cells[index] = PageCell {pages.len,r};
                }
            }
            if remaining == order.len { return false; }
            order.resize(remaining,0);
            let width = if tight { min((right+3)/4*4,size.w) } else { size.w };
            let height = if tight { min((bottom+3)/4*4,size.h) } else { size.h };
            pages.push(PixelRect {0,0,width,height});
            break;
        }
    }
    return true;
}
