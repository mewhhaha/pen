// GTEX v3 image graphs. Resolve shape, lifetime and work limits for the
// complete graph before allocating any image or evaluating its operations.
import std;
import json;
import math;
import binary;
import jpeg;
import math_ext;
import resize;

enum ImageOp { Source, Tile, Power, Scale, Luma, Blur, Subtract, Abs, Join, Normal }

struct ImageStep {
    op: ImageOp = ImageOp.Source,
    a: i64 = -1,
    b: i64 = -1,
    factor: f64 = 0.0,
    scale: f64[4] = [0.0; 4],
    offset: f64[4] = [0.0; 4],
    clamp: bool = false,
    channels: i64 = 3,
    last_use: i64 = 0,
    start: i64 = 0,
    bank: i64 = 0,
}

fn image_numbers(node: json::Node?, count: i64, data: f64[:]) -> bool {
    if !node { return false; }
    match node.val { Arr a => { if a.count != count { return false; } }, _ => { return false; }, }
    var n .= node.first;
    var i: i64 = 0;
    while n {
        let v,ok = json::as_f64(n);
        if !ok || !is_finite_f64(v) { return false; }
        data[i] = v;
        n .= n.next;
        i += 1;
    }
    return true;
}

fn image_step(n: json::Node?, prev: const ImageStep[:], s: ImageStep&) -> bool {
    if !n { return false; }
    var keys: i64 = 0;
    match n.val { Obj o => { keys = o.count; }, _ => { return false; }, }
    let op,ok = json::as_string(json::member(n,"op"));
    if !ok { return false; }
    if op == "source" { return keys == 1 && prev.len == 0; }
    let pair = op == "subtract" || op == "join";
    let a,valid = json::as_i64(json::member(n,if pair { "a" } else { "input" }));
    if !valid || a < 0 || a >= prev.len { return false; }
    s.a = a;
    s.channels = prev[a].channels;
    if pair {
        let b,have_b = json::as_i64(json::member(n,"b"));
        if keys != 3 || !have_b || b < 0 || b >= prev.len { return false; }
        s.b = b;
        if op == "subtract" { s.op = ImageOp.Subtract; return s.channels == prev[b].channels; }
        s.op = ImageOp.Join;
        s.channels += prev[b].channels;
        return s.channels <= 4;
    }
    if op == "abs" { s.op = ImageOp.Abs; return keys == 2; }
    if op == "luma" {
        if s.channels != 3 { return false; }
        s.op = ImageOp.Luma;
        s.channels = 1;
        return keys == 3 && image_numbers(json::member(n,"weights"),3,s.scale);
    }
    if op == "power" || op == "scale" {
        let clamped,have_clamp = json::as_bool(json::member(n,"clamp"));
        if !have_clamp { return false; }
        s.clamp = clamped;
        if op == "scale" {
            s.op = ImageOp.Scale;
            return keys == 5 && image_numbers(json::member(n,"scale"),s.channels,s.scale)
                    && image_numbers(json::member(n,"offset"),s.channels,s.offset);
        }
    }
    let key = if op == "blur" { "sigma" } else if op == "normal" { "strength" } else { "exponent" };
    let value,number = json::as_f64(json::member(n,key));
    if !number || !is_finite_f64(value) { return false; }
    s.factor = value;
    if op == "power" { s.op = ImageOp.Power; return keys == 4 && value > 0.0; }
    if op == "tile" { s.op = ImageOp.Tile; return keys == 3 && value > 0.0; }
    if keys != 3 || s.channels != 1 { return false; }
    if op == "blur" { s.op = ImageOp.Blur; return value > 0.0 && value <= 24.0; }
    if op == "normal" { s.op = ImageOp.Normal; s.channels = 2; return true; }
    return false;
}

fn image_graph(raw: const u8[:], area: i64, channels: i64, steps: ImageStep[>..]&, sizes: i64[:]) -> bool {
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = json::parse(raw,doc,decoded);
    if !root { return false; }
    match root.val { Obj o => { if o.count != 1 { return false; } }, _ => { return false; }, }
    let nodes = json::member(root,"nodes");
    if !nodes { return false; }
    match nodes.val { Arr a => { if a.count < 1 || a.count > 32 { return false; } }, _ => { return false; }, }
    var node .= nodes.first;
    var work: i64 = 0;
    while node {
        let i = steps.len;
        var s = ImageStep {last_use: i};
        if !image_step(node,steps,s) { return false; }
        if s.a >= 0 { steps[s.a].last_use = i; }
        if s.b >= 0 { steps[s.b].last_use = i; }
        match s.op {
            Blur => { work += ((s.factor*6.0+3.0) as! i64)*2*area; },
            _ => {},
        }
        steps.push(s);
        node .= node.next;
    }
    if work > 400000000 || steps[steps.len-1].channels != channels { return false; }

    // Each growable array has a separate memory limit in Direct Wasm.
    // Reuse dead channels and choose the bank with the lowest resulting
    // peak. A 1024² RGB operation can otherwise exhaust one region simply
    // by keeping two previous images alive while producing the next.
    for i in steps.len {
        let size = area*steps[i].channels;
        var best: i64 = 0;
        for bank in sizes.len {
            var offset: i64 = 0;
            var j: i64 = 0;
            while j < i {
                let prev = steps[j];
                if prev.bank == bank && prev.last_use >= i && prev.start < offset+size && offset < prev.start+prev.channels*area {
                    offset = prev.start+prev.channels*area;
                    j = 0;
                } else { j += 1; }
            }
            if bank == 0 || offset+size < best {
                steps[i].bank = bank;
                steps[i].start = offset;
                best = offset+size;
            }
        }
        let bank = steps[i].bank;
        sizes[bank] = max(sizes[bank],best);
    }
    return true;
}

fn image_blur(w: i64, h: i64, sigma: f64, input: const f64[:], out: f64[:]) {
    let radius = max(1,floor(3.0*sigma) as! i64);
    let taps = 2*radius+1;
    var kernel: f64[145] = [0.0; 145];
    var sum: f64 = 0.0;
    for i in taps {
        let d = (i-radius) as f64;
        kernel[i] = exp_pure(-d*d/(2.0*sigma*sigma));
        sum += kernel[i];
    }
    for i in taps { kernel[i] /= sum; }

    // Only the vertically filtered current row is needed by the second
    // pass. Wrap both axes to preserve the tile boundary.
    var row: f64[>..] = [];
    row.resize(w,0.0);
    for y in h {
        for x in w { row[x] = 0.0; }
        for k in taps {
            let at = ((y+radius-k)&(h-1))*w;
            let weight = kernel[k];
            for x in w { row[x] += input[at+x]*weight; }
        }
        for x in w {
            var value: f64 = 0.0;
            for k in taps { value += row[(x+radius-k)&(w-1)]*kernel[k]; }
            out[y*w+x] = value;
        }
    }
}

fn image_tile(w: i64, h: i64, channels: i64, exponent: f64, input: const f64[:], out: f64[:]) {
    var weights: f64[>..] = [];
    for x in w { weights.push(pow_pure(sin_pure(PI*((x as f64)+0.5)/(w as f64)),exponent)); }
    for y in h {
        let wy = pow_pure(sin_pure(PI*((y as f64)+0.5)/(h as f64)),exponent);
        let other = ((y+h/2)&(h-1))*w;
        for x in w {
            let weight = weights[x]*wy;
            let at = (y*w+x)*channels;
            let shifted = (other+((x+w/2)&(w-1)))*channels;
            for c in channels { out[at+c] = input[at+c]*weight+input[shifted+c]*(1.0-weight); }
        }
    }
}

fn image_normal(w: i64, h: i64, strength: f64, input: const f64[:], out: f64[:]) {
    for y in h {
        let above = ((y-1)&(h-1))*w;
        let below = ((y+1)&(h-1))*w;
        for x in w {
            let dx = (input[y*w+((x+1)&(w-1))]-input[y*w+((x-1)&(w-1))])*0.5*strength;
            let dy = (input[below+x]-input[above+x])*0.5*strength;
            let length = sqrt(dx*dx+dy*dy+1.0);
            out[(y*w+x)*2] = -dx/length*0.5+0.5;
            out[(y*w+x)*2+1] = dy/length*0.5+0.5;
        }
    }
}

fn image_apply(s: ImageStep, w: i64, h: i64, a: const f64[:], b: const f64[:], out: f64[:]) -> bool {
    match s.op {
        Source => { return false; },
        Tile => { image_tile(w,h,s.channels,s.factor,a,out); },
        Blur => { image_blur(w,h,s.factor,a,out); },
        Normal => { image_normal(w,h,s.factor,a,out); },
        Power => {
            for value,i in a {
                let v = if s.clamp { clamp_f64(value,0.0,1.0) } else { value };
                if v == 0.0 { out[i] = 0.0; continue; }
                if v < 0.0 && floor(s.factor) != s.factor { return false; }
                let exponent = s.factor*log_pure(abs(v));
                if exponent > 709.782712893384 { return false; }
                let y = if exponent > 709.0 { exp_pure(exponent-LN2)*2.0 } else { exp_pure(exponent) };
                let odd = s.factor < 9007199254740992.0 && ((s.factor as! i64)&1) != 0;
                out[i] = if v < 0.0 && odd { -y } else { y };
            }
        },
        Scale => {
            for value,i in a {
                let c = i%s.channels;
                let v = value*s.scale[c]+s.offset[c];
                out[i] = if s.clamp { clamp_f64(v,0.0,1.0) } else { v };
            }
        },
        Luma => {
            for i in w*h { out[i] = a[i*3]*s.scale[0]+a[i*3+1]*s.scale[1]+a[i*3+2]*s.scale[2]; }
        },
        Abs => { for v,i in a { out[i] = abs(v); } },
        Subtract => { for v,i in a { out[i] = v-b[i]; } },
        Join => {
            let n = a.len/(w*h);
            let m = s.channels-n;
            for i in w*h {
                for j in n { out[i*s.channels+j] = a[i*n+j]; }
                for j in m { out[i*s.channels+n+j] = b[i*m+j]; }
            }
        },
    }
    for v in out { if !is_finite_f64(v) { return false; } }
    return true;
}

fn texture_byte(v: f64) -> u8 {
    return (clamp_f64(v,0.0,1.0)*255.0+0.5) as! u8;
}

fn texture_linear(v: f64) -> f64 {
    return if v <= 0.04045 { v/12.92 } else { pow_pure((v+0.055)/1.055,2.4) };
}

// The first level is quantized once. Downsample its linear color or
// three-dimensional normals without re-quantizing between successive levels.
fn recipe_mips(width: i64, height: i64, kind: u8, channels: i64, values: f64[:], pixels: u8[>..]&) {
    var w = width;
    var h = height;
    var total: i64 = 0;
    while w > 1 || h > 1 {
        w = max(1,w/2);
        h = max(1,h/2);
        total += w*h*channels;
    }
    var start = pixels.len+total;
    pixels.resize(start+width*height*channels,0);
    for i in width*height*channels { pixels[start+i] = texture_byte(values[i]); }
    let stride = if kind == 4 { 3 } else { channels };
    var linear: f64[256] = [0.0; 256];
    if kind == 1 { for j in 256 { linear[j] = texture_linear((j as f64)/255.0); } }
    for i in width*height {
        let at = i*stride;
        for c in channels {
            let b = pixels[start+i*channels+c];
            values[at+c] = if kind == 1 && c < 3 { linear[b] } else { (b as f64)/255.0 };
        }
        if kind == 4 {
            let x = values[at]*2.0-1.0;
            let y = values[at+1]*2.0-1.0;
            values[at] = x;
            values[at+1] = y;
            values[at+2] = sqrt(max(0.0,1.0-x*x-y*y));
        }
    }

    w = width;
    h = height;
    while w > 1 || h > 1 {
        let nw = max(1,w/2);
        let nh = max(1,h/2);
        start -= nw*nh*channels;
        for y in nh {
            for x in nw {
                let top = (2*y*w+2*x)*stride;
                let bottom = top+min(h-1,1)*w*stride;
                let right = min(w-1,1)*stride;
                let at = (y*nw+x)*stride;
                let pos = start+(y*nw+x)*channels;
                for c in stride {
                    values[at+c] = (values[top+c]+values[top+right+c]+values[bottom+c]+values[bottom+right+c])*0.25;
                }
                if kind == 4 {
                    let nx = values[at];
                    let ny = values[at+1];
                    let nz = values[at+2];
                    let norm = max(0.000001,sqrt(nx*nx+ny*ny+nz*nz));
                    pixels[pos] = texture_byte(nx/norm*0.5+0.5);
                    pixels[pos+1] = texture_byte(ny/norm*0.5+0.5);
                } else {
                    for c in channels {
                        let v = values[at+c];
                        pixels[pos+c] = if kind == 1 && c < 3 { linear_to_srgb_u8(v) } else { texture_byte(v) };
                    }
                }
            }
        }
        w = nw;
        h = nh;
    }
}

fn generate_texture(body: const u8[:], w: i64, h: i64, kind: u8, channels: i64, pixels: u8[>..]&) -> bool {
    if (w&(w-1)) != 0 || (h&(h-1)) != 0 || w*h > 1024*1024 || body.len < 4 || body.len > 8*1024*1024 { return false; }
    if (kind != 1 && kind != 3 && kind != 4) || (kind == 4 && channels != 2) { return false; }
    let size = binary::u32le(body,0) as i64;
    if size > 65536 || size+4 >= body.len { return false; }
    let area = w*h;
    var graph: ImageStep[>..] = [];
    var sizes: i64[4] = [0;4];
    if !image_graph(body[4..4+size],area,channels,graph,sizes) { return false; }
    var first: f64[>..] = [];
    var second: f64[>..] = [];
    var third: f64[>..] = [];
    var fourth: f64[>..] = [];
    first.resize(max(sizes[0],area*channels),0.0);
    second.resize(sizes[1],0.0);
    third.resize(sizes[2],0.0);
    fourth.resize(sizes[3],0.0);
    var work = [first[..],second[..],third[..],fourth[..]];
    {
        var input: u8[>..] = [];
        let iw,ih,ok = jpeg_decode(body[4+size..],input,4096*4096,false);
        if !ok { return false; }
        resize_rgb(input,iw,ih,w,h,work[0][..area*3]);
    }
    for i in 1..graph.len {
        let s = graph[i];
        let a = graph[s.a];
        let b = if s.b >= 0 { graph[s.b] } else { ImageStep {channels: 0} };
        if !image_apply(s,w,h,work[a.bank][a.start..a.start+area*a.channels],work[b.bank][b.start..b.start+area*b.channels],
                        work[s.bank][s.start..s.start+area*s.channels]) { return false; }
    }
    let last = graph[graph.len-1];
    // Output and every temporary are dead after level zero is converted.
    // Reuse the arena (at least three channels for RGB) for the pyramid.
    if last.bank != 0 || last.start != 0 {
        for i in area*channels { work[0][i] = work[last.bank][last.start+i]; }
    }
    recipe_mips(w,h,kind,channels,work[0],pixels);
    return true;
}
