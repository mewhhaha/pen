// Compare RGB channels on the same 0..1 scale as Pen's visual tests.
import std;
import os;
import math;
import png;

struct PictureDifference {
    rmse: f64 = 0.0,
    largest: f64 = 0.0,
    changed: f64 = 0.0,
}

fn compare_picture(w: i64, h: i64, actual: const u8[:], expected: const u8[:],
                   difference: const u8[:]) -> PictureDifference,bool {
    var golden: u8[>..] = [];
    let gw,gh,decoded = png_decode_rgba(expected,golden);
    if !decoded || w != gw || h != gh || w <= 0 || h <= 0 || actual.len != golden.len {
        write_stderr("cannot compare pictures with different dimensions or invalid PNG data\n");
        return PictureDifference {},false;
    }
    return compare_rgba(w,h,actual,golden,difference);
}

fn compare_rgba(w: i64, h: i64, actual: const u8[:], golden: const u8[:],
                difference: const u8[:]) -> PictureDifference,bool {
    var preview: u8[>..] = [];
    preview.resize(actual.len,255);
    var largest: i64 = 0;
    var squares: f64 = 0.0;
    var changed: i64 = 0;
    for i in w*h {
        let start = 4*i;
        var base: i64 = 0;
        var high: i64 = 0;
        for c in 3 {
            let reference = golden[start+c] as i64;
            let delta = abs((actual[start+c] as i64)-reference);
            high = max(high,delta);
            base += reference;
            squares += (delta*delta) as f64;
        }
        base /= 12;
        largest = max(largest,high);
        if high > 8 { changed += 1; }
        preview[start] = min(255,base+high*4) as u8;
        preview[start+1] = base as u8;
        preview[start+2] = base as u8;
    }
    if largest > 0 {
        var encoded: u8[>..] = [];
        if !png_encode_rgba(w,h,preview,encoded) || !write_file(difference,encoded) {
            write_stderr("could not write image differences\n");
            return PictureDifference {},false;
        }
    }
    let pixels = (w*h) as f64;
    return PictureDifference {
        rmse: sqrt(squares/(pixels*3.0))/255.0,
        largest: (largest as f64)/255.0,
        changed: (changed as f64)/pixels,
    },true;
}
