// Accumulate stacks during interpreter execution only. Frame indices and
// counts stay valid across a restore using the same decoded module.
import std;

struct VmFrame {
    func_idx: i64,
    pc: i64,        // stack bytecode, exact when the frame stops
    fp: i64,
    ip: i64,        // register code, or -1 when running stack bytecode
}

const SAMPLE_NS: i64 = 1000000;
const FLAME_DEPTH: i64 = 128;

struct SampleClock {
    active: bool = false,
    due: i64 = 0,
    remaining: i64 = SAMPLE_NS,
}

struct SampleCall {
    function: i64 = -1,
    first_child: i64 = 0,
    next: i64 = 0,
    samples: i64 = 0,
    alone: i64 = 0,
}

fn sample_stack(tree: SampleCall[>..]&, frames: const VmFrame[:]) {
    // Limit memory even on a long capture of many distinct stacks. Keep
    // the leaf for the hottest-function list when the graph cuts off.
    if frames.len == 0 || tree.len+FLAME_DEPTH+1 > 131072 { return; }
    var parent: i64 = 0;
    tree[0].samples += 1;
    let depth = min(frames.len,FLAME_DEPTH+1);
    for i in depth {
        let f = frames[if i == FLAME_DEPTH { frames.len-1 } else { i }].func_idx;
        var child = tree[parent].first_child;
        while child != 0 && tree[child].function != f { child = tree[child].next; }
        if child == 0 {
            child = tree.len;
            tree.push(SampleCall {function:f,next:tree[parent].first_child});
            tree[parent].first_child = child;
        }
        tree[child].samples += 1;
        parent = child;
    }
    tree[parent].alone += 1;
}
