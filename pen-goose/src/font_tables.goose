// Unhinted TrueType outlines. Offsets in the table directory point into
// the original file, including for the first face in a collection.
import std;
import math;
import msdf_geometry;

fn tt_u(data: const u8[:],i: i64) -> i64 {
    if i < 0 || i+2 > data.len { return 0; }
    return (data[i] as i64)*256+data[i+1];
}
fn tt_i(data: const u8[:],i: i64) -> i64 {
    let v = tt_u(data,i);
    return if v >= 32768 { v-65536 } else { v };
}
fn tt_long(data: const u8[:],i: i64) -> i64 { return tt_u(data,i)*65536+tt_u(data,i+2); }

fn tt_table(data: const u8[:],tag: const u8[:]) -> const u8[:] {
    var base: i64 = 0;
    if data.len >= 16 && data[..4] == "ttcf" { base = tt_long(data,12); }
    let count = tt_u(data,base+4);
    if base+12+16*count <= data.len {
        for j in count {
            let i = base+12+16*j;
            if data[i..i+4] != tag { continue; }
            let at = tt_long(data,i+8);
            let end = at+tt_long(data,i+12);
            if end <= data.len { return data[at..end]; }
        }
    }
    return data[..0];
}

struct TtPoint { p: MsPoint, flags: i64 }
root struct TtOutline {
    points: TtPoint[>..] = [],
    ends: i64[>..] = [],
    offsets: MsPoint[>..] = [],
    components: i64 = 0,
    origin: f64 = 0.0,
    advance: f64 = 0.0,
}
