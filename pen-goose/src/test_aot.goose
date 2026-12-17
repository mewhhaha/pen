import engine from "../platform/native";
// One fresh process per test. The launcher compiles the guest once per module
// and sets this process's working directory to its private temporary directory.
import std;
import os;
import guest;
import wasm_vm;
import aot_sites;
import aot_meter;
import wasm_symbols;
import wasm_dec;

extern "./guest.so" {
    fn wtime_aot_abi_version() -> u32;
    fn wtime_aot_new(user: u64, host: u64, pages: u64, trap: u8&) -> u64;
    fn wtime_aot_drop(handle: u64);
    fn wtime_aot_call_export(handle: u64, name: const u8&, len: i64, arg_bits: u64,
                             value: u64&, trap: u8&) -> i32;
}

extern "libc.so.6" {
    fn memcpy(dst: u8&, src: u64, len: u64) -> u64;
}

fn invoke(handle: u64, name: const u8[:], value: u64&, trap: u8&) -> i32 {
    if name.len == 0 { return 3; }
    return wtime_aot_call_export(handle,name[0],name.len,0,value,trap);
}

fn check_array(handle: u64, ptr: u64, tag: u8, detail: u8[>..]&) -> bool {
    var addr: u64 = 0;
    var n: u64 = 0;
    wtime_aot_mem_data(handle,addr,n);
    if addr == 0 || ptr%4 != 0 || ptr > 0xffffffff || ptr+4 > n { return false; }
    var data: u8[>..] = [];
    data.resize(4,0);
    let _ = memcpy(data[0],addr+ptr,4);
    let size = 4+4*(mem_r32(data,0) as u64);
    if ptr+size > n { return false; }
    data.resize(size as i64,0);
    let _ = memcpy(data[0],addr+ptr,size);
    return test_report(data,0,tag,detail);
}

fn run_case(handle: u64, name: const u8[:], kind: i64, tag: u8, flags: i64, detail: u8[>..]&) -> bool {
    var value: u64 = 0;
    var trap: u8 = 0;
    if (flags & 1) != 0 && invoke(handle,"squid:ownership_enter",value,trap) != 0 { return false; }
    if (flags & 2) != 0 && invoke(handle,"squid:reset",value,trap) != 0 { return false; }
    if (flags&8) != 0 { let _ = aot_site(handle,true); }
    let status = invoke(handle,name,value,trap);
    if status != 0 {
        // Only a guest trap satisfies an expectation. wtime reports host
        // errors and missing exports separately. Trap 1 is unreachable.
        if status == 1 && (kind == 1 || (kind == 2 && trap == 1)) { return true; }
        format(detail,"wtime status ",status,", trap ",trap);
        if status == 1 {
            let site: u32 = if (flags&8) != 0 { aot_site(handle,false) } else { 0 };
            var stack: u64[>..] = [];
            if (flags&16) != 0 { debug_stack(handle,stack); }
            var wasm: u8[>..] = [];
            var code = WasmModule {};
            if (site != 0 || stack.len != 0) && read_file("guest.wasm",wasm) &&
               decode_with_code(wasm,code,[],[],WasmCode.Skip) {
                describe_trap(detail,code,site);
                var frames: GuestSite[>..] = [];
                for frame in stack {
                    frames.push(GuestSite {(frame>>32) as! i64,(frame&0xffffffff) as! i64});
                }
                guest_backtrace(detail,code,frames);
            }
        }
        return false;
    }
    if kind > 0 { detail.append("expected trap, returned normally"); return false; }
    var ok = tag == VTYPE_UNIT && value == 0;
    if tag == VTYPE_BOOL {
        ok = value == 1;
        if !ok { detail.append("returned false or invalid Bool"); }
    }
    if tag == VTYPE_ARRAY_U32 || tag == VTYPE_ARRAY_F32 {
        ok = check_array(handle,value,tag,detail);
        if !ok && detail.len == 0 { detail.append("malformed check report"); }
    }
    if (flags & 4) != 0 && invoke(handle,"squid:finish_invocation",value,trap) != 0 { return false; }
    if (flags & 1) != 0 && invoke(handle,"squid:ownership_leave",value,trap) != 0 { return false; }
    return ok;
}

fn main() {
    if arg_count() != 5 || wtime_aot_abi_version() != 1 { write_stderr("expected wtime-aot library API 1\n"); exit(2); }
    let argv = args();
    let kind,ok1 = parse_int(argv[2]);
    let tag,ok2 = parse_int(argv[3]);
    let flags,ok3 = parse_int(argv[4]);
    if !ok1 || !ok2 || !ok3 { exit(2); }
    var trap: u8 = 0;
    let handle = wtime_aot_new(0,0,MAX_MEM_PAGES as u64,trap);
    if handle == 0 { write_stderr(str("failed to instantiate, trap ",trap,"\n")); exit(2); }
    var detail: u8[>..] = [];
    let ok = run_case(handle,argv[1],kind,tag as! u8,flags,detail);
    wtime_aot_drop(handle);
    if !ok {
        if detail.len > 0 { write_stderr(str(detail,"\n")); }
        exit(1);
    }
}
