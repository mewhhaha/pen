// Forsyth post-transform cache ordering, matching pen-gltf. Each live
// adjacency entry names a triangle corner. The reverse map lets us remove
// a face in constant time even when many triangles share a vertex.
import std;
import math;

struct GlVertex {
    first: i64 = 0, live: i64 = 0, score: f32 = 0.0,
}

fn gl_score(live: i64, pos: i64, cache_scores: const f32[:], valence: const f32[:]) -> f32 {
    if live == 0 { return -1.0; }
    let base = if live < valence.len { valence[live] } else { 2.0/sqrt(live as f32) };
    if pos >= cache_scores.len { return base; }
    return base+cache_scores[pos];
}

fn gl_cache_order(indices: i64[>..]&, count: i64) {
    let faces = indices.len/3;
    if faces < 3 { return; }
    var cache_scores: f32[32] = [0.75;32];
    var valence: f32[64] = [0.0;64];
    let step: f32 = 1.0/29.0;
    for i in 3..32 {
        let v = 1.0-((i-3) as f32)*step;
        cache_scores[i] = ((v as f64)*sqrt(v as f64)) as! f32;
    }
    for i in 1..64 { valence[i] = (2.0/sqrt(i as f64)) as! f32; }

    var vertices: GlVertex[>..] = [];
    vertices.resize(count,GlVertex {});
    for index in indices { vertices[index].live += 1; }
    var start: i64 = 0;
    for &v in vertices {
        v.first = start;
        start += v.live;
        v.score = gl_score(v.live,32,cache_scores,valence);
        v.live = 0;
    }
    var adjacent: i64[>..] = [];
    var reverse: i64[>..] = [];
    adjacent.resize(indices.len,0);
    reverse.resize(indices.len,0);
    var scores: f32[>..] = [];
    scores.resize(faces,0.0);
    for id,corner in indices {
        let slot = vertices[id].first+vertices[id].live;
        adjacent[slot] = corner;
        reverse[corner] = slot;
        vertices[id].live += 1;
        scores[corner/3] += vertices[id].score;
    }
    var best: i64 = 0;
    for value,i in scores { if value >= scores[best] { best = i; } }
    var scan: i64 = 0;
    var cache: i64[35] = [0;35];
    var size: i64 = 0;
    var result: i64[>..] = [];
    var emitted: bool[>..] = [];
    emitted.resize(faces,false);
    for _ in faces {
        if emitted[best] {
            while scan < faces && emitted[scan] { scan += 1; }
            best = scan;
        }
        emitted[best] = true;
        for c in 3 {
            let corner = best*3+c;
            let id = indices[corner];
            result.push(id);
            vertices[id].live -= 1;
            let tail = adjacent[vertices[id].first+vertices[id].live];
            adjacent[reverse[corner]] = tail;
            reverse[tail] = reverse[corner];
            var slot: i64 = 0;
            while slot < size && cache[slot] != id { slot += 1; }
            if slot == size { size += 1; }
            while slot > 0 { cache[slot] = cache[slot-1]; slot -= 1; }
            cache[0] = id;
        }
        // Evictions change face scores first. Then visit the resident
        // vertices in cache order, considering up to 64 candidates each.
        var highest: f32 = -3.4028234e38;
        let evicted = if size > 32 { size-32 } else { 0 };
        for j in size {
            let pos = if j < evicted { size-1-j } else { j-evicted };
            let id = cache[pos];
            let v = vertices[id];
            let score = gl_score(v.live,pos,cache_scores,valence);
            vertices[id].score = score;
            let delta = score-v.score;
            for k in v.live {
                let t = adjacent[v.first+k]/3;
                scores[t] += delta;
                if pos < 32 && k < 64 && scores[t] > highest {
                    highest = scores[t];
                    best = t;
                }
            }
        }
        size -= evicted;
    }
    for value,i in result { indices[i] = value; }
}
