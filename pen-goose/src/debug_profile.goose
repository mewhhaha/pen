// The console reads the same flame packet as the remote protocol. Derive
// both the flat list and the tree from one set of interpreter samples.
import std;
import packets;
import protocol;
import wasm_dec;
import wasm_vm;
import vm_profile;

fn profile_control(vm: WasmVm&, action: i64, reply: f32[>..]&) {
    if action == 1 {
        if vm.profile.len == 0 { vm.profile.push(SampleCall {}); }
        vm.sampling.active = true;
    } else if action == 0 && vm.sampling.active {
        vm.sampling.active = false;
        vm.next_poll = if vm.deadline_ns > 0 { vm.steps+1 } else { 0 };
    } else if action == 2 && vm.profile.len != 0 {
        vm.profile.clear();
        vm.profile.push(SampleCall {});
        vm.sampling.remaining = SAMPLE_NS;
    }
    reply[2] = if vm.profile.len == 0 { 0.0 } else { vm.profile[0].samples as f32 };
    reply.push(reply[2]);
    reply.push(if vm.sampling.active { 1.0 } else { 0.0 });
}

fn profile_name(m: const WasmModule&, f: i64, reply: f32[>..]&) {
    let at = reply.len;
    reply.push(0.0);
    let symbol = mod_str(m,m.funcs[f].name_span);
    if symbol.len > 0 { utf8_to_codepoints(symbol[..min(symbol.len,256)],reply); }
    else {
        for ex in m.exports {
            if ex.kind == 0 && ex.index == f {
                let name = mod_str(m,ex.name_span);
                utf8_to_codepoints(name[..min(name.len,256)],reply);
                break;
            }
        }
        if reply.len == at+1 { utf8_to_codepoints(str("function ",f),reply); }
    }
    if reply.len > at+65 { reply.resize(at+65,0.0); }
    reply[at] = (reply.len-at-1) as f32;
}

struct RankedCall {
    index: i64,
    function: i64,
    samples: i64,
}

fn profile_rank(list: RankedCall[>..]&, c: RankedCall, limit: i64) {
    var at = list.len;
    while at > 0 {
        let prev = list[at-1];
        if prev.samples > c.samples || (prev.samples == c.samples && prev.function < c.function) { break; }
        at -= 1;
    }
    if at == limit { return; }
    if list.len < limit { list.push(c); }
    var end = list.len-1;
    while end > at { list[end] = list[end-1]; end -= 1; }
    list[at] = c;
}

struct FlameVisit {
    index: i64,
    depth: i64,
    first: i64,
}

fn flame_answer(m: const WasmModule&, tree: const SampleCall[:], reply: f32[>..]&) {
    if tree.len == 0 { return; }
    let total = tree[0].samples;
    reply[2] = total as f32;
    var counts: i64[>..] = [];
    counts.resize(m.funcs.len,0);
    for c in tree[1..] { counts[c.function] += c.alone; }
    var ranked: RankedCall[>..] = [];
    for samples,f in counts {
        if samples > 0 { profile_rank(ranked,RankedCall {0,f,samples},8); }
    }
    reply.push(ranked.len as f32);
    for c in ranked {
        reply.push(c.function as f32);
        reply.push(c.samples as f32);
        profile_name(m,c.function,reply);
    }
    let least = max(1,(total+399)/400);
    var todo: FlameVisit[>..] = [];
    todo.push(FlameVisit {0,0,0});
    var nodes: i64 = 0;
    while todo.len > 0 {
        let visit = todo[todo.len-1];
        todo.pop();
        let c = tree[visit.index];
        if visit.depth > 0 {
            if reply.len+70 > MAX_SERVICE_DATA+4 { break; }
            reply.push((visit.depth-1) as f32);
            reply.push(c.function as f32);
            reply.push(visit.first as f32);
            reply.push(c.samples as f32);
            reply.push(c.alone as f32);
            profile_name(m,c.function,reply);
            nodes += 1;
            if nodes == 300 { break; }
        }
        if visit.depth >= FLAME_DEPTH { continue; }
        ranked.clear();
        var child = c.first_child;
        var end = visit.first;
        while child != 0 {
            let item = tree[child];
            if item.samples >= least {
                profile_rank(ranked,RankedCall {child,item.function,item.samples},400);
                end += item.samples;
            }
            child = item.next;
        }
        // Reverse push keeps the hottest child first on the depth-first walk.
        for i in ranked.len {
            let item = ranked[ranked.len-1-i];
            end -= item.samples;
            todo.push(FlameVisit {item.index,visit.depth+1,end});
        }
    }
}
