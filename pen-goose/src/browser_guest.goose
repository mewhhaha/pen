// Browser WebAssembly is a device for invoking functions and copying bytes.
// Keep all ABI decisions, array validation and session state in Goose.
import std;
import binary;
import wasm_dec;
import wasm_symbols;
import wasm_vm;
import session_state;
import aot_client;

extern fn web_release(slot: i64) = "pen_release";
extern fn web_module(slot: i64, data: const u8[:]) -> bool = "pen_module";
extern fn web_copy_game(dst: i64, src: i64) = "pen_copy_module";
extern fn web_new(slot: i64, module_name: const u8[:], name: const u8[:], cap: bool) -> bool = "pen_instance";
extern fn web_invoke(slot: i64, name: const u8[:], value: u32) -> i64 = "pen_invoke";
extern fn web_main(slot: i64, name: const u8[:]) -> i64 = "pen_main";
extern fn web_resume(slot: i64, ptr: u32) -> i64 = "pen_resume";
extern fn web_error_stack(slot: i64, data: u8[:]) -> i64 = "pen_error_stack";
extern fn web_capacity(slot: i64) -> i64 = "pen_capacity";
extern fn web_load_bytes(slot: i64, addr: i64, data: u8[:]) = "pen_load";
extern fn web_store_bytes(slot: i64, addr: i64, data: const u8[:]) = "pen_store";

// Limit growth just as the interpreter does. Rewrite only the private
// module's unshared memory32 limit, keeping the packaged game intact.
fn web_compile_game(s: PenSession&, wasm: const u8[:], m: const WasmModule&) -> bool {
    s.web_shift = 0;
    if !game_exchange_import(m) || !m.has_mem || m.mem_min > MAX_MEM_PAGES { return false; }
    var exported = false;
    for e in m.exports { if e.kind == 2 && e.index == 0 { exported = true; } }
    if !exported { return false; }
    var r = Rdr { pos: 8, end: wasm.len, bad: false };
    while r.pos < r.end {
        let start = r.pos;
        let section = r_u8(wasm,r);
        let size = r_uleb(wasm,r);
        if r.bad || size > (r.end-r.pos) as! u64 { return false; }
        let end = r.pos + (size as! i64);
        if section == 5 {
            if r_uleb(wasm,r) != 1 { return false; }
            let flags = r_u8(wasm,r);
            if flags > 1 || r_uleb(wasm,r) != m.mem_min as u64 { return false; }
            if flags == 1 && r_uleb(wasm,r) != m.mem_max as u64 { return false; }
            if r.bad || r.pos != end || m.mem_max > 65536 { return false; }
            if m.mem_max <= MAX_MEM_PAGES { return web_module(s.web_slot,wasm); }
            var limits: u8[>..] = [];
            limits.push(1);
            limits.push(1);
            format_uleb(limits,m.mem_min);
            format_uleb(limits,MAX_MEM_PAGES);
            var data: u8[>..] = [];
            data.append(wasm[..start+1]);
            format_uleb(data,limits.len);
            data.append(limits);
            // The engine reports offsets in this private copy. Source
            // maps use the original module, before rewriting the limit.
            s.web_shift = data.len-end;
            data.append(wasm[end..]);
            return web_module(s.web_slot,data);
        }
        r.pos = end;
    }
    return false;
}

// V8 and Firefox both include wasm-function[N]:0xOFFSET in the
// exception stack. Keep the function even if the offset is absent.
fn web_stack_line(text: u8[:], shift: i64, functions: i64, frames: GuestSite[>..]&) -> bool {
    let marker = "wasm-function[";
    let at = find(text,marker);
    if at < 0 { return false; }
    let rest = text[at+marker.len..];
    let end = find(rest,"]");
    if end <= 0 { return false; }
    let index,valid = parse_int(rest[..end]);
    if !valid || index < 0 || index >= functions { return false; }
    var site = GuestSite {function:index};
    if starts_with(rest[end+1..],":0x") {
        let value = rest[end+4..];
        var digits: i64 = 0;
        while digits < value.len {
            let c = value[digits];
            if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') && !(c >= 'A' && c <= 'F') { break; }
            digits += 1;
        }
        let offset,ok = parse_int(value[..digits],16);
        if ok && offset >= shift && offset <= 4294967295 { site.offset = offset-shift; }
    }
    frames.push(site);
    return true;
}

fn web_trap(s: PenSession&,m: const WasmModule&) {
    if guest_trap_sites(m) && web_capacity(s.web_slot) >= TRAP_SITE_OFFSET+4 {
        var word: u8[4] = [0;4];
        web_load_bytes(s.web_slot,TRAP_SITE_OFFSET,word);
        describe_trap(s.err,m,binary::u32le(word,0));
    }
    var stack: u8[>..] = [];
    stack.resize(65536,0);
    let count = web_error_stack(s.web_slot,stack);
    if count <= 0 || count > stack.len { return; }
    var frames: GuestSite[>..] = [];
    var start: i64 = 0;
    for i in count+1 {
        if i == count || stack[i] == 10 {
            // On a synchronous trap JSPI also reports the JS trampoline
            // and the enclosing player. Only the guest owns map offsets.
            let guest = web_stack_line(stack[start..i],s.web_shift,m.funcs.len,frames);
            if !guest && frames.len != 0 { break; }
            start = i+1;
        }
    }
    guest_backtrace(s.err,m,frames);
}

fn web_response(s: PenSession&, m: const WasmModule&, ptr: i64) -> bool {
    let capacity = web_capacity(s.web_slot);
    if ptr < 4 || ptr%4 != 0 || ptr+4 > capacity || capacity > MAX_MEM_PAGES*65536 {
        s.err.append("guest exited, trapped or returned an invalid packet pointer");
        if ptr == -1 { web_trap(s,m); }
        return false;
    }
    var header: u8[4] = [0;4];
    web_load_bytes(s.web_slot,ptr,header);
    let bytes = (binary::u32le(header,0) as i64)*4;
    if ptr+4+bytes > capacity { s.err.append("guest packet exceeds memory"); return false; }
    s.aot_bytes.clear();
    format_uleb(s.aot_bytes,bytes);
    let offset = s.aot_bytes.len;
    s.aot_bytes.resize(offset+bytes,0);
    web_load_bytes(s.web_slot,ptr+4,s.aot_bytes[offset..]);
    let lanes,ok = from_bytes<f32[]>(s.aot_bytes);
    if !ok { s.err.append("invalid guest array"); return false; }
    s.raw_resp.clear();
    s.raw_resp.append(lanes);
    return true;
}

fn web_hook(slot: i64, m: const WasmModule&, index: i64, arg: u32) -> bool {
    if index < 0 { return true; }
    for e in m.exports {
        if e.kind == 0 && e.index == index { return web_invoke(slot,mod_str(m,e.name_span),arg) >= 0; }
    }
    return false;
}

fn web_start_game(s: PenSession&, m: const WasmModule&) -> bool {
    let slot = s.web_slot;
    let host = m.imports[0];
    let cap = m.abi_kind == ABI_SQUID;
    if !web_new(slot,mod_str(m,host.mod_span),mod_str(m,host.name_span),cap) {
        s.err.append("guest instantiate failed"); return false;
    }
    if cap && m.abi_version == 3 {
        s.leave_func = mod_find_export(m,"squid:ownership_leave",0);
        if web_invoke(slot,"squid:ownership_enter",0) < 0 { s.err.append("guest ownership enter failed"); web_trap(s,m); return false; }
    }
    if !web_hook(slot,m,s.reset_func,0) { s.err.append("guest arena reset failed"); web_trap(s,m); return false; }
    if guest_trap_sites(m) && web_capacity(slot) >= TRAP_SITE_OFFSET+4 {
        let zero: u8[4] = [0;4];
        web_store_bytes(slot,TRAP_SITE_OFFSET,zero);
    }
    return web_response(s,m,web_main(slot,if cap { "main" } else { "pen:main" }));
}

fn web_exchange_game(s: PenSession&, m: const WasmModule&, stop: bool) -> bool {
    let slot = s.web_slot;
    let size = 4+4*s.req_buf.len;
    if size > MAX_MEM_PAGES*65536 { s.err.append("request too large"); return false; }
    let alloc = if mod_find_export(m,"pen:allocate",0) == s.alloc_func { "pen:allocate" } else { "squid:allocate" };
    let ptr = web_invoke(slot,alloc,size as u32);
    if ptr < 4 || ptr%4 != 0 || ptr+size > web_capacity(slot) {
        s.err.append("invalid guest allocation");
        if ptr == -1 { web_trap(s,m); }
        return false;
    }
    s.aot_bytes.clear();
    binary::write_u32le(s.aot_bytes,s.req_buf.len as u32);
    web_store_bytes(slot,ptr,s.aot_bytes);
    web_store_bytes(slot,ptr+4,bytes_of(s.req_buf));
    let result = web_resume(slot,ptr as u32);
    if !stop { return web_response(s,m,result); }
    if result == -1 { s.err.append("guest cleanup failed"); web_trap(s,m); return false; }
    if result != 0 || !web_hook(slot,m,s.leave_func,0) || !web_hook(slot,m,s.finish_func,0) ||
       !web_hook(slot,m,s.reset_func,0) || (s.leave_func >= 0 &&
       (!web_hook(slot,m,s.leave_func,2) || !web_hook(slot,m,s.reset_func,0))) {
        s.err.append("guest cleanup failed"); web_trap(s,m); return false;
    }
    return true;
}
