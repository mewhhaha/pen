// Mesh instance recipes use Python's integer-seeded MT19937 stream.
// Expand the recipe once on asset load; the shader receives 20 floats
// per record regardless of how the mesh was authored.
import std;
import engine;
import asset_yield;
import binary;
import json;
import json_parse;
import math;
import math_ext;
import text_util;

struct RecipeRandom {
    state: u32[624] = [0;624],
    at: i64 = 624,
}

fn recipe_seed(r: RecipeRandom&, seed: u32) {
    r.state[0] = 19650218;
    for i in 1..624 {
        let v = r.state[i-1];
        r.state[i] = 1812433253*(v^(v>>30))+(i as! u32);
    }
    var i: i64 = 1;
    for _ in 624 {
        let v = r.state[i-1];
        r.state[i] = (r.state[i]^((v^(v>>30))*1664525))+seed;
        i += 1;
        if i >= 624 { r.state[0] = r.state[623]; i = 1; }
    }
    for _ in 623 {
        let v = r.state[i-1];
        r.state[i] = (r.state[i]^((v^(v>>30))*1566083941))-(i as! u32);
        i += 1;
        if i >= 624 { r.state[0] = r.state[623]; i = 1; }
    }
    r.state[0] = 0x80000000;
}

fn recipe_random(r: RecipeRandom&) -> u32 {
    if r.at == 624 {
        for i in 624 {
            let y = (r.state[i]&0x80000000)|(r.state[(i+1)%624]&0x7fffffff);
            let odd: u32 = if (y&1) != 0 { 0x9908b0df } else { 0 };
            r.state[i] = r.state[(i+397)%624]^(y>>1)^odd;
        }
        r.at = 0;
    }
    var y = r.state[r.at];
    r.at += 1;
    y ^= y>>11;
    y ^= (y<<7)&0x9d2c5680;
    y ^= (y<<15)&0xefc60000;
    return y^(y>>18);
}

enum RecipeOp {
    Literal, Input, Random, Lookup, Add, Subtract, Multiply, Divide, Minimum, Maximum, Less,
    Sin, Cos, Exp, Sqrt, Floor, Round, Select, MixBits,
}
struct RecipeStep {
    op: RecipeOp = RecipeOp.Literal,
    a: i64 = 0, b: i64 = 0, c: i64 = 0,
    scalar: f64 = 0.0, multiplier: u32 = 0,
}

fn recipe_int(n: json::Node?, key: const u8[:]) -> i64 {
    let v,ok = json::as_i64(json::member(n,key));
    return if ok && v >= 0 { v } else { -1 };
}

fn recipe_step(n: json::Node?, limit: i64, stride: i64, tables: i64, s: RecipeStep&) -> bool {
    if !n { return false; }
    var count: i64 = 0;
    match n.val { Obj o => { count = o.count; }, _ => { return false; }, }
    let op,ok = json::as_string(json::member(n,"op"));
    if !ok { return false; }
    if op == "constant" {
        let v,valid = json::as_f64(json::member(n,"value"));
        s.scalar = v;
        return count == 2 && valid && is_finite_f64(v);
    }
    if op == "input" {
        s.op = RecipeOp.Input;
        s.a = recipe_int(n,"lane");
        return count == 2 && s.a >= 0 && s.a < stride;
    }
    if op == "random" || op == "lookup" {
        s.a = recipe_int(n,"index");
        if s.a < 0 || s.a >= limit { return false; }
        if op == "random" { s.op = RecipeOp.Random; return count == 2; }
        s.op = RecipeOp.Lookup;
        s.b = recipe_int(n,"table");
        return count == 3 && s.b >= 0 && s.b < tables;
    }
    if op == "select" {
        s.op = RecipeOp.Select;
        s.a = recipe_int(n,"test");
        s.b = recipe_int(n,"yes");
        s.c = recipe_int(n,"no");
        return count == 4 && s.a >= 0 && s.a < limit && s.b >= 0 && s.b < limit && s.c >= 0 && s.c < limit;
    }
    if json::member(n,"input") {
        s.a = recipe_int(n,"input");
        if s.a < 0 || s.a >= limit { return false; }
        if op == "sin" { s.op = RecipeOp.Sin; }
        else if op == "cos" { s.op = RecipeOp.Cos; }
        else if op == "exp" { s.op = RecipeOp.Exp; }
        else if op == "sqrt" { s.op = RecipeOp.Sqrt; }
        else if op == "floor" { s.op = RecipeOp.Floor; }
        else if op == "round" {
            s.op = RecipeOp.Round;
            let v,valid = json::as_f64(json::member(n,"units"));
            s.scalar = v;
            return count == 3 && valid && is_finite_f64(v) && v > 0.0;
        } else if op == "mix_bits" {
            s.op = RecipeOp.MixBits;
            s.b = recipe_int(n,"shift");
            s.c = recipe_int(n,"final_shift");
            let mult = recipe_int(n,"multiplier");
            if mult < 0 || mult > 0xffffffff { return false; }
            s.multiplier = mult as! u32;
            return count == 5 && s.b >= 0 && s.b < 32 && s.c >= 0 && s.c < 32;
        } else { return false; }
        return count == 2;
    }
    if op == "add" { s.op = RecipeOp.Add; }
    else if op == "subtract" { s.op = RecipeOp.Subtract; }
    else if op == "multiply" { s.op = RecipeOp.Multiply; }
    else if op == "divide" { s.op = RecipeOp.Divide; }
    else if op == "min" { s.op = RecipeOp.Minimum; }
    else if op == "max" { s.op = RecipeOp.Maximum; }
    else if op == "less" { s.op = RecipeOp.Less; }
    else { return false; }
    s.a = recipe_int(n,"a");
    s.b = recipe_int(n,"b");
    return count == 3 && s.a >= 0 && s.a < limit && s.b >= 0 && s.b < limit;
}

fn recipe_nodes(raw: const u8[:], stride: i64, tables: i64, steps: RecipeStep[>..]&) -> bool {
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let list,_ = parse_json(raw,doc,decoded);
    if !list || !json_is_arr(list) { return false; }
    var n .= list.first;
    while n {
        var step = RecipeStep {};
        if steps.len >= 2048 || !recipe_step(n,steps.len,stride,tables,step) { return false; }
        steps.push(step);
        n .= n.next;
    }
    return steps.len > 0;
}

fn recipe_nearest(x: f64) -> f64 {
    if x == 0.0 { return x; }
    if x < 0.0 && x >= -0.5 { return binary::f64_of_bits(0x8000000000000000); }
    let n = floor(x);
    let delta = x-n;
    if delta < 0.5 || (delta == 0.5 && floor(n*0.5) == n*0.5) { return n; }
    return n+1.0;
}

// Evaluate a small group of records together. Each step reads the
// preceding columns in the same order as scalar evaluation. The operand
// checks in recipe_step guarantee all references point backwards.
fn recipe_batch(steps: const RecipeStep[:], rows: const f64[:], stride: i64,
                random: const f64[:], offsets: const i64[:], tables: const f64[:],
                v: f64[:]) -> bool {
    let n = rows.len/stride;
    for s,i in steps {
        let dst = v[i*n..(i+1)*n];
        let a = s.a*n;
        let b = s.b*n;
        match s.op {
            Literal => { for j in n { dst[j] = s.scalar; } },
            Input => { for j in n { dst[j] = rows[j*stride+s.a]; } },
            Random => {
                for j in n {
                    let x = v[a+j];
                    if x < 0.0 || x >= (random.len as f64) || floor(x) != x { return false; }
                    dst[j] = random[x as! i64];
                }
            },
            Lookup => {
                let base = offsets[s.b];
                let end = (offsets[s.b+1]-base) as f64;
                for j in n {
                    let x = v[a+j];
                    if x < 0.0 || x >= end || floor(x) != x { return false; }
                    dst[j] = tables[base+(x as! i64)];
                }
            },
            Add => { for j in n { dst[j] = v[a+j]+v[b+j]; } },
            Subtract => { for j in n { dst[j] = v[a+j]-v[b+j]; } },
            Multiply => { for j in n { dst[j] = v[a+j]*v[b+j]; } },
            Divide => {
                for j in n {
                    if v[b+j] == 0.0 { return false; }
                    dst[j] = v[a+j]/v[b+j];
                }
            },
            Minimum => { for j in n { dst[j] = min_f64(v[a+j],v[b+j]); } },
            Maximum => { for j in n { dst[j] = max_f64(v[a+j],v[b+j]); } },
            Less => { for j in n { dst[j] = if v[a+j] < v[b+j] { 1.0 } else { 0.0 }; } },
            Sin => { for j in n { dst[j] = sin_pure(v[a+j]); } },
            Cos => { for j in n { dst[j] = cos_pure(v[a+j]); } },
            Exp => {
                for j in n {
                    let x = v[a+j];
                    if x > 709.782712893384 { return false; }
                    dst[j] = if x > 709.0 { exp_pure(x-LN2)*2.0 } else { exp_pure(x) };
                }
            },
            Sqrt => {
                for j in n {
                    if v[a+j] < 0.0 { return false; }
                    dst[j] = sqrt(v[a+j]);
                }
            },
            Floor => { for j in n { dst[j] = floor(v[a+j]); } },
            Round => { for j in n { dst[j] = recipe_nearest(v[a+j]*s.scalar)/s.scalar; } },
            Select => { for j in n { dst[j] = if v[a+j] != 0.0 { v[b+j] } else { v[s.c*n+j] }; } },
            MixBits => {
                for j in n {
                    let x = v[a+j];
                    let u = (x-floor(x/4294967296.0)*4294967296.0) as! u32;
                    let mixed = (u^(u>>(s.b as! u32)))*s.multiplier;
                    dst[j] = (mixed^(mixed>>(s.c as! u32))) as f64;
                }
            },
        }
        for x in dst { if !is_finite_f64(x) { return false; } }
    }
    return true;
}

fn recipe_numbers(r: json::Reader&, data: f64[>..]&, limit: i64) {
    json::each_element(r) {
        let v = json::read_number(r);
        if is_finite_f64(v) && data.len < limit { data.push(v); }
        else { json::fail(r,"invalid recipe data"); }
    }
}

fn generate_instances(raw: const u8[:], data: f32[>..]&) -> bool {
    var r = json::reader(raw);
    let keys: const u8[:][8] = ["version","seed","random_draws","stride","inputs","tables","nodes","output"];
    var seen: u32 = 0;
    var seed: i64 = 0;
    var draws: i64 = 0;
    var stride: i64 = 0;
    var inputs: f64[>..] = [];
    var offsets: i64[>..] = [0];
    var tables: f64[>..] = [];
    var start: i64 = 0;
    var end: i64 = 0;
    var output: i64[>..] = [];
    json::each_member(r) {
        var flag: u32 = 0;
        for key,i in keys { if key == it { flag = 1 << (i as! u32); } }
        if flag == 0 || (flag&seen) != 0 { json::fail(r,"invalid recipe field"); }
        else if it == "version" { if json::read_int(r) != 1 { json::fail(r,"invalid recipe version"); } }
        else if it == "seed" { seed = json::read_int(r); }
        else if it == "random_draws" { draws = json::read_int(r); }
        else if it == "stride" { stride = json::read_int(r); }
        else if it == "inputs" { recipe_numbers(r,inputs,1600000); }
        else if it == "tables" {
            json::each_element(r) {
                if offsets.len > 16 { json::fail(r,"too many recipe tables"); }
                else { recipe_numbers(r,tables,1000000); offsets.push(tables.len); }
            }
        } else if it == "nodes" { start = r.pos; json::skip(r); end = r.pos; }
        else if it == "output" {
            json::each_element(r) {
                if output.len >= 20 { json::fail(r,"too many recipe outputs"); }
                else { output.push(json::read_int(r)); }
            }
        }
        seen |= flag;
    }
    if !json::finish(r) || seen != 255 || seed < 0 || seed > 0xffffffff || draws < 0 || draws > 4000000 ||
       stride < 1 || stride > 16 || inputs.len%stride != 0 || inputs.len == 0 || output.len != 20 { return false; }
    let count = inputs.len/stride;
    var steps: RecipeStep[>..] = [];
    if count > 100000 || !recipe_nodes(raw[start..end],stride,offsets.len-1,steps) ||
       count*steps.len > 150000000 { return false; }
    for k in output { if k < 0 || k >= steps.len { return false; } }

    var rng = RecipeRandom {};
    recipe_seed(rng,seed as! u32);
    var random: f64[>..] = [];
    for i in draws {
        let a = recipe_random(rng)>>5;
        let b = recipe_random(rng)>>6;
        random.push(((a as f64)*67108864.0+(b as f64))/9007199254740992.0);
        const if WEB_GUEST { if (i&32767) == 32767 { asset_checkpoint(); } }
    }
    var v: f64[>..] = [];
    let batch = min(count,64);
    v.resize(steps.len*batch,0.0);
    var work: i64 = 0;
    var first: i64 = 0;
    while first < count {
        let n = min(count-first,batch);
        if !recipe_batch(steps,inputs[first*stride..(first+n)*stride],stride,random,offsets,tables,v) {
            return false;
        }
        for j in n {
            for k in output { data.push(v[k*n+j] as! f32); }
        }
        first += n;
        const if WEB_GUEST {
            work += n*max(steps.len,output.len);
            if work >= 65536 { asset_checkpoint(); work = 0; }
        }
    }
    return true;
}
