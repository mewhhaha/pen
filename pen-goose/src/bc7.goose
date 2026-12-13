// BC7 modes 6, 5, 1 and 7. Fit the full set first, then test rotations
// and the two partitions with the smallest estimated squared error.
import std;
import block_fit;

// BC7 two-subset partitions, in bit order, and the second subset's anchor.
const BC_PARTITIONS: i64[64] = [
    0xcccc,0x8888,0xeeee,0xecc8,0xc880,0xfeec,0xfec8,0xec80,0xc800,0xffec,0xfe80,0xe800,0xffe8,0xff00,0xfff0,0xf000,
    0xf710,0x008e,0x7100,0x08ce,0x008c,0x7310,0x3100,0x8cce,0x088c,0x3110,0x6666,0x366c,0x17e8,0x0ff0,0x718e,0x399c,
    0xaaaa,0xf0f0,0x5a5a,0x33cc,0x3c3c,0x55aa,0x9696,0xa55a,0x73ce,0x13c8,0x324c,0x3bdc,0x6996,0xc33c,0x9966,0x0660,
    0x0272,0x04e4,0x4e40,0x2720,0xc936,0x936c,0x39c6,0x639c,0x9336,0x9cc6,0x817e,0xe718,0xccf0,0x0fcc,0x7744,0xee22,
];
const BC_ANCHORS: i64[64] = [
    15,15,15,15,15,15,15,15,15,15,15,15,15,15,15,15,15,2,8,2,2,8,8,15,2,8,2,2,8,8,2,2,
    15,15,6,8,2,8,15,15,2,8,2,2,2,15,15,6,6,2,6,8,15,15,2,2,15,15,15,15,15,2,2,15,
];

struct BcMoments {
    count: f32 = 0.0, sum: f32[4] = [0.0;4], products: f32[16] = [0.0;16],
}

fn bc_moments(t: const TexelBlock&, mask: i64, channels: i64) -> BcMoments {
    var m = BcMoments {};
    for i in 16 {
        if ((mask>>i)&1) == 0 { continue; }
        m.count += 1.0;
        for c in channels {
            let v = t.data[4*i+c] as f32;
            m.sum[c] += v;
            for d in channels { m.products[4*c+d] += v*(t.data[4*i+d] as f32); }
        }
    }
    return m;
}

fn bc_spread(m: const BcMoments&, channels: i64, steps: f32) -> f32 {
    var scatter: f32[16] = [0.0;16];
    var total: f32 = 0.0;
    for c in channels {
        for d in channels { scatter[4*c+d] = m.products[4*c+d]-m.sum[c]*m.sum[d]/m.count; }
        total += scatter[5*c];
    }
    var axis: f32[4] = [0.0;4];
    let along = principal_axis(scatter,1,axis);
    return total-along+along/(steps*steps);
}

fn bc_partitions(t: const TexelBlock&, layout: BlockLayout, partitions: i64[:]) {
    let all = bc_moments(t,65535,layout.end);
    let steps = ((1<<layout.index_bits)-1) as f32;
    var best: f32 = 1.0e20;
    var second = best;
    for mask,i in BC_PARTITIONS {
        let b = bc_moments(t,mask,layout.end);
        var a = all;
        a.count -= b.count;
        for c in 4 { a.sum[c] -= b.sum[c]; }
        for c in 16 { a.products[c] -= b.products[c]; }
        let error = bc_spread(a,layout.end,steps)+bc_spread(b,layout.end,steps);
        if error < second {
            if error < best {
                second = best;
                partitions[1] = partitions[0];
                best = error;
                partitions[0] = i;
            } else {
                second = error;
                partitions[1] = i;
            }
        }
    }
}

fn bc_fit(t: const TexelBlock&, layout: BlockLayout, anchor: i64) -> BlockFit {
    let unused: i64[1] = [0];
    var fit = fit_texels(t,layout,unused);
    if fit.indices[anchor] >= (1<<(layout.index_bits-1)) { flip_fit(fit,layout.index_bits); }
    return fit;
}

fn bc_codes(bits: TextureBits&, fit: const BlockFit&, c: i64, width: i64) {
    block_put(bits,fit.codes[c],width);
    block_put(bits,fit.codes[4+c],width);
}

fn bc_indices(bits: TextureBits&, fit: const BlockFit&, width: i64) {
    for idx,j in fit.indices { block_put(bits,idx,width-((j == 0) as i64)); }
}

fn bc_pair(t: const TexelBlock&, layout: BlockLayout, part: i64, bits: TextureBits&) -> i64 {
    let mode = if layout.end == 3 { 1 } else { 7 };
    let mask = BC_PARTITIONS[part];
    let anchor = BC_ANCHORS[part];
    var members: TexelBlock[2] = [TexelBlock { count: 0 };2];
    var positions: i64[16] = [0;16];
    for i in 16 {
        let side: TexelBlock& = members[(mask>>i)&1];
        positions[i] = side.count;
        for c in 4 { side.data[4*side.count+c] = t.data[4*i+c]; }
        side.count += 1;
    }
    let fits: BlockFit[2] = [bc_fit(members[0],layout,0),bc_fit(members[1],layout,positions[anchor])];
    block_put(bits,1<<mode,mode+1);
    block_put(bits,part,6);
    for c in layout.end {
        for j in 2 { bc_codes(bits,fits[j],c,layout.bits); }
    }
    for j in 2 {
        for i in layout.pbits { block_put(bits,fits[j].pbits[i],1); }
    }
    for pos,i in positions {
        let index = fits[(mask>>i)&1].indices[pos];
        block_put(bits,index,layout.index_bits-((i == 0 || i == anchor) as i64));
    }
    return fits[0].error+fits[1].error;
}

fn bc7_block(t: const TexelBlock&, opaque: bool, out: u8[>..]&) {
    let both = bc_fit(t,BlockLayout { bits: 7,pbits: 2,index_bits: 4 },0);
    var error = both.error;
    var best = TextureBits {};
    block_put(best,64,7);
    for c in 4 { bc_codes(best,both,c,7); }
    for v in both.pbits { block_put(best,v,1); }
    bc_indices(best,both,4);

    for rotation in 4 {
        if error == 0 { break; }
        var rotated = t;
        if rotation > 0 {
            for i in 16 {
                let j = 4*i+rotation-1;
                rotated.data[j] = t.data[4*i+3];
                rotated.data[4*i+3] = t.data[j];
            }
        }
        let rgb = bc_fit(rotated,BlockLayout { end: 3,bits: 7,index_bits: 2 },0);
        let alpha = bc_fit(rotated,BlockLayout { start: 3,bits: 8,index_bits: 2 },0);
        if rgb.error+alpha.error >= error { continue; }
        error = rgb.error+alpha.error;
        best = TextureBits {};
        block_put(best,32,6);
        block_put(best,rotation,2);
        for c in 3 { bc_codes(best,rgb,c,7); }
        bc_codes(best,alpha,3,8);
        bc_indices(best,rgb,2);
        bc_indices(best,alpha,2);
    }
    if error > 0 {
        let layout = if opaque { BlockLayout { end: 3,bits: 6,pbits: 1,index_bits: 3 } }
                     else { BlockLayout { bits: 5,pbits: 2,index_bits: 2 } };
        var partitions: i64[2] = [0;2];
        bc_partitions(t,layout,partitions);
        for part in partitions {
            var bits = TextureBits {};
            let candidate = bc_pair(t,layout,part,bits);
            if candidate < error { best = bits; error = candidate; }
        }
    }
    out.append(best.bytes);
}
