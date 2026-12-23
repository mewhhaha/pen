// Copies between a host and the linear memory of a program that process.c
// or its tests entered. No reference into guest memory outlives a call.
import std;

extern fn wt_load(dst: u8&, src: u64, n: i64);
extern fn wt_store(dst: u64, src: const u8&, n: i64);
extern fn wt_reserve(ctx: u64, control: u64, bytes: i64) -> u64;
extern fn wt_length(ctx: u64) -> u64;

struct AddressSpace {
    ctx: u64,
    base: u64,
    length: u64,
}

fn contains(view: AddressSpace, at: u64, size: u64) -> bool {
    return at <= view.length && size <= view.length-at;
}

fn read_slice(view: AddressSpace, at: u64, n: u64, dst: u8[>..]&) -> bool {
    if !contains(view,at,n) { return false; }
    dst.resize(n as i64,0);
    if n > 0 { wt_load(dst[0],view.base+at,dst.len); }
    return true;
}

fn store_slice(view: AddressSpace, at: u64, data: const u8[:]) -> bool {
    if !contains(view,at,data.len as u64) { return false; }
    if data.len > 0 { wt_store(view.base+at,data[0],data.len); }
    return true;
}

fn append_slice(view: AddressSpace, control: u64, data: const u8[:]) -> bool {
    if data.len == 0 { return true; }
    let at = wt_reserve(view.ctx,control,data.len);
    let grown = AddressSpace {ctx:view.ctx, base:view.base, length:wt_length(view.ctx)};
    return store_slice(grown,at,data);
}

fn flag(value: bool) -> u64 { if value { 1 } else { 0 } }
