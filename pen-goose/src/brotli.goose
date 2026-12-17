// RFC 7932. One prefix code per alphabet, without context switching,
// dictionary references or a second window of history. Encode the shared
// LZ77 matches with a fresh set of trees in every meta-block.
import std;
import deflate;

struct BrSymbol {
    count: i64 = 0,
    code: u32 = 0,
    width: u32 = 0,
}

struct BrNode {
    weight: i64,
    index: i64,
}

fn br_tree(symbols: BrSymbol[:], out: u8[>..]&, bits: DeflateBits&) {
    var queue: BrNode[>..] = [];
    var parent: i64[>..] = [];
    var depth: u32[>..] = [];
    var floor: i64 = 1;
    var last: i64 = 0;
    loop {
        queue.clear();
        for i in symbols.len {
            if symbols[i].count > 0 {
                queue.push(BrNode {max(floor,symbols[i].count),i});
                last = i;
            }
        }
        if queue.len < 2 {
            // A single-symbol tree takes no data bits, including the
            // unused distance alphabet of a literal-only block.
            emit_bits(out,bits,1,4);
            emit_bits(out,bits,last as u32,(64-clz((symbols.len-1) as u64)) as u32);
            return;
        }
        sort(queue) { a,b => a.weight < b.weight || (a.weight == b.weight && a.index < b.index) };
        let leaves = queue.len;
        parent.resize(leaves*2,0);
        depth.resize(leaves*2,0);
        var leaf: i64 = 0;
        var branch = leaves;
        // The new internal nodes form a second sorted queue.
        for _ in leaves-1 {
            var weight: i64 = 0;
            for _ in 2 {
                var node = branch;
                if leaf < leaves && (branch == queue.len || queue[leaf].weight <= queue[branch].weight) {
                    node = leaf;
                    leaf += 1;
                } else { branch += 1; }
                parent[node] = queue.len;
                weight += queue[node].weight;
            }
            queue.push(BrNode {weight,-1});
        }
        var i = queue.len-1;
        depth[i] = 0;
        var width: u32 = 0;
        while i > 0 {
            i -= 1;
            depth[i] = depth[parent[i]]+1;
            width = max(width,depth[i]);
            if i < leaves { symbols[queue[i].index].width = depth[i]; }
        }
        if width <= 15 { break; }
        floor *= 2;
    }
    // Code lengths 0..15 have equal four-bit codes. Skip the two
    // repetition symbols, then stop as soon as the tree is complete.
    emit_bits(out,bits,0,2);
    for i in 18 { emit_bits(out,bits,if i == 6 || i == 8 { 0 } else { 1 },2); }
    var next: u32[16] = [0;16];
    for i in last+1 {
        let w = symbols[i].width;
        emit_bits(out,bits,reverse_code(w,4),4);
        if w > 0 { next[w as i64] += 1; }
    }
    var code: u32 = 0;
    for i in 1..16 {
        let count = next[i];
        next[i] = code;
        code = (code+count)<<1;
    }
    for i in last+1 {
        let w = symbols[i].width;
        if w > 0 {
            symbols[i].code = reverse_code(next[w as i64],w);
            next[w as i64] += 1;
        }
    }
}

const BR_INSERT: i64[24] = [0,1,2,3,4,5,6,8,10,14,18,26,34,50,66,98,130,194,322,578,1090,2114,6210,22594];
const BR_COPY: i64[20] = [2,3,4,5,6,7,8,9,10,12,14,18,22,30,38,54,70,102,134,198];
const BR_INSERT_BITS: u32[24] = [0,0,0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,7,8,9,10,12,14,24];
const BR_COPY_BITS: u32[20] = [0,0,0,0,0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,7];
const BR_GROUP: i64[9] = [2,3,6,4,5,8,7,9,10];

struct BrRun {
    literals: i32,
    length: u16,
    distance: u16,
    command: u16,
    insert_code: u8,
    copy_code: u8,
    dist_code: u8,
}

fn br_write(out: u8[>..]&, bits: DeflateBits&, sym: const BrSymbol&) {
    emit_bits(out,bits,sym.code,sym.width);
}

// The caller supplies 1..2^24 bytes per meta-block. The 64 KiB window
// covers every distance emitted by the 32 KiB match search.
fn brotli_block(raw: const u8[:], out: u8[>..]&, bits: DeflateBits&, first: bool, final: bool) {
    var runs: BrRun[>..] = [];
    var literals: BrSymbol[256] = [BrSymbol {};256];
    var commands: BrSymbol[704] = [BrSymbol {};704];
    var distances: BrSymbol[64] = [BrSymbol {};64];
    lz_matches(raw) { start,at,length,distance =>
        let count = at-start;
        for b in raw[start..at] { literals[b as i64].count += 1; }
        var ins: i64 = 0;
        while ins < 23 && count >= BR_INSERT[ins+1] { ins += 1; }
        var copy: i64 = 0;
        while copy < 19 && length >= BR_COPY[copy+1] { copy += 1; }
        let cmd = BR_GROUP[(ins/8)*3+copy/8]*64+(ins%8)*8+copy%8;
        commands[cmd].count += 1;
        var dc: i64 = 0;
        if distance > 0 {
            let extra = 62-clz((distance+3) as u64);
            dc = 14+2*extra+(((distance+3)>>(extra as! i64))&1);
            distances[dc].count += 1;
        }
        runs.push(BrRun {count as i32,length as u16,distance as u16,cmd as u16,ins as u8,copy as u8,dc as u8});
    };
    if first { emit_bits(out,bits,0,1); }
    emit_bits(out,bits,if final { 1 } else { 0 },if final { 2 } else { 1 });
    let groups: u32 = if raw.len <= 65536 { 0 } else if raw.len <= 1048576 { 1 } else { 2 };
    emit_bits(out,bits,groups,2);
    emit_bits(out,bits,(raw.len-1) as u32,16+4*groups);
    if !final { emit_bits(out,bits,0,1); }
    emit_bits(out,bits,0,13);
    br_tree(literals,out,bits);
    br_tree(commands,out,bits);
    br_tree(distances,out,bits);
    var pos: i64 = 0;
    for run in runs {
        let ins = run.insert_code as i64;
        let copy = run.copy_code as i64;
        br_write(out,bits,commands[run.command as i64]);
        emit_bits(out,bits,((run.literals as i64)-BR_INSERT[ins]) as u32,BR_INSERT_BITS[ins]);
        emit_bits(out,bits,(max(2,run.length as i64)-BR_COPY[copy]) as u32,BR_COPY_BITS[copy]);
        let end = pos+(run.literals as i64);
        for b in raw[pos..end] { br_write(out,bits,literals[b as i64]); }
        pos = end+(run.length as i64);
        if run.distance > 0 {
            let dc = run.dist_code as i64;
            br_write(out,bits,distances[dc]);
            let width = ((dc-14)/2) as u32;
            emit_bits(out,bits,((run.distance as u32)+3)&((1<<width)-1),width);
        }
    }
    if final && bits.used > 0 { out.push(bits.word as! u8); }
}
