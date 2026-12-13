// PENPATCH binary deltas use 64-byte windows, variable-length integers
// and two operations. Verify candidate bytes before emitting a copy.
import std;

struct WindowSum { a: u32 = 0, b: u32 = 0 }

fn delta_sum(data: const u8[:], at: i64) -> WindowSum {
    var sum = WindowSum {};
    for i in 64 {
        sum.a += data[at+i] as u32;
        sum.b += sum.a;
    }
    return sum;
}

fn delta_key(sum: WindowSum) -> u32 { (sum.b << 16)^sum.a }

fn delta_slot(table: const i64[:], keys: const u32[:], key: u32) -> i64 {
    let mask = table.len-1;
    var index = (((key^(key>>16)) as u64 * 2654435761) & (mask as u64)) as i64;
    while table[index] >= 0 && keys[table[index]] != key { index = (index+1)&mask; }
    return index;
}

fn delta_number(out: u8[>..]&, value: i64) {
    var n = value;
    while n >= 128 { out.push(((n&127)|128) as u8); n >>= 7; }
    out.push(n as u8);
}

fn delta_insert(out: u8[>..]&, bytes: const u8[:]) {
    if bytes.len > 0 {
        out.push(1);
        delta_number(out,bytes.len);
        out.append(bytes);
    }
}

fn delta_diff(before: const u8[:], after: const u8[:], out: u8[>..]&) {
    let blocks = before.len/64;
    var cap: i64 = 2;
    while cap < blocks*2 { cap *= 2; }
    var table: i64[>..] = [];
    var keys: u32[>..] = [];
    table.resize(cap,-1);
    for i in blocks {
        let key = delta_key(delta_sum(before,i*64));
        let slot = delta_slot(table,keys,key);
        if table[slot] < 0 { table[slot] = i; }
        keys.push(key);
    }
    var at: i64 = 0;
    var first: i64 = 0;
    var sum = WindowSum {};
    while at+64 <= after.len {
        if at == first { sum = delta_sum(after,at); }
        let start = table[delta_slot(table,keys,delta_key(sum))]*64;
        if start >= 0 && before[start..start+64] == after[at..at+64] {
            var back: i64 = 0;
            while at-back > first && start > back && before[start-back-1] == after[at-back-1] { back += 1; }
            var run: i64 = 64;
            while at+run < after.len && start+run < before.len && before[start+run] == after[at+run] { run += 1; }
            delta_insert(out,after[first..at-back]);
            out.push(0);
            delta_number(out,start-back);
            delta_number(out,run+back);
            at += run;
            first = at;
        } else {
            if at+64 == after.len { break; }
            let leaving = after[at] as u32;
            sum.a = sum.a-leaving+(after[at+64] as u32);
            sum.b = sum.b-64*leaving+sum.a;
            at += 1;
        }
    }
    delta_insert(out,after[first..]);
}

fn delta_read(input: const u8[:], at: i64&) -> i64 {
    var n: i64 = 0;
    for i in 9 {
        if at >= input.len { return -1; }
        let b = input[at];
        at += 1;
        n |= ((b&127) as i64) << (7*i);
        if b < 128 { return n; }
    }
    return -1;
}

fn delta_apply(before: const u8[:], delta: const u8[:], size: i64, out: u8[>..]&) -> bool {
    var at: i64 = 0;
    while at < delta.len {
        let tag = delta[at];
        at += 1;
        if tag > 1 { return false; }
        let source = if tag == 0 { delta_read(delta,at) } else { 0 };
        let count = delta_read(delta,at);
        if count < 0 || count > size-out.len { return false; }
        if tag == 0 {
            if source < 0 || count > before.len-source { return false; }
            out.append(before[source..source+count]);
        } else {
            if count > delta.len-at { return false; }
            out.append(delta[at..at+count]);
            at += count;
        }
    }
    return out.len == size;
}
