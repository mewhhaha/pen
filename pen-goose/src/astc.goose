// ASTC 4x4, one partition with a weight per texel and 192 endpoint
// levels. Opaque blocks can spend the alpha budget on extra weight bits.
import std;
import block_fit;

struct AstcTables {
    nearest: i64[256] = [0;256],
    trits: i64[243] = [0;243],
}

fn astc_tables(tab: AstcTables&) {
    for &best,target in tab.nearest {
        for v in 1..192 {
            if abs(astc_value(v)-target) < abs(astc_value(best)-target) { best = v; }
        }
    }
    // Invert the five-trit unpacking, preferring the lowest legal byte.
    for i in 256 {
        let v = 255-i;
        var c = v&31;
        var a = (v>>5)&3;
        var b = v>>7;
        if ((v>>2)&7) == 7 { c = ((v>>5)<<2)|(v&3); a = 2; b = 2; }
        else if a == 3 { a = b; b = 2; }
        var x = c&3;
        var y = (c>>2)&3;
        var z = c>>4;
        if x == 3 { x = min(2,y); y = z; z = 2; }
        else if y == 3 { y = 2; z = 2; }
        tab.trits[x+3*y+9*z+27*a+81*b] = v;
    }
}

fn astc_block(t: const TexelBlock&, opaque: bool, tab: const AstcTables&, out: u8[>..]&) {
    var flat = true;
    for i in 4..64 { if t.data[i] != t.data[i%4] { flat = false; break; } }
    if flat {
        out.push(252); out.push(253);
        for _ in 6 { out.push(255); }
        for c in 4 { out.push(t.data[c] as u8); out.push(t.data[c] as u8); }
        return;
    }
    var fit = fit_texels(t,BlockLayout {},tab.nearest);
    var rgb = false;
    if opaque {
        let other = fit_texels(t,BlockLayout { end: 3, index_bits: 4 },tab.nearest);
        if other.error < fit.error { fit = other; rgb = true; }
    }
    let width = if rgb { 4 } else { 3 };
    var delta: i64 = 0;
    for c in 3 { delta += astc_value(fit.codes[c+4])-astc_value(fit.codes[c]); }
    if delta < 0 { flip_fit(fit,width); }
    var bits = TextureBits {};
    block_put(bits,if rgb { 578 } else { 83 },11);
    block_put(bits,0,2);
    block_put(bits,if rgb { 8 } else { 12 },4);
    let count = if rgb { 6 } else { 8 };
    let shares: i64[5] = [2,2,1,2,1];
    for group in 2 {
        let n = min(count-group*5,5);
        var index: i64 = 0;
        for j in n {
            let at = group*5+n-1-j;
            index = 3*index+(fit.codes[at/2+4*(at%2)]>>6);
        }
        var packed = tab.trits[index];
        for j in n {
            let at = group*5+j;
            block_put(bits,fit.codes[at/2+4*(at%2)]&63,6);
            block_put(bits,packed,shares[j]);
            packed >>= shares[j];
        }
    }
    for code,i in fit.indices {
        for j in width {
            let dest = 127-i*width-j;
            bits.bytes[dest/8] |= (((code>>j)&1)<<(dest%8)) as u8;
        }
    }
    out.append(bits.bytes);
}
