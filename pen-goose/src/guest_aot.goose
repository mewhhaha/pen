// One game instance per process, with a private wtime-aot library. Link
// callbacks separately so entering them never re-enters this Goose runtime.
import std;
import binary;
import aot_sites;
import os;
import aot_wire;
import aot_io;
import device_entry;
import native_library;
import aot_meter;
import wasm_vm;

extern "./guest.so" {
    fn wtime_aot_abi_version() -> u32;
    fn wtime_aot_import_count() -> u32;
    fn wtime_aot_new(user: AotExchange&, host: u64, pages: u64, trap: u8&) -> u64;
    fn wtime_aot_drop(handle: u64);
    fn wtime_aot_call_export(handle: u64, name: const u8&, len: i64, arg_bits: u64,
                             value: u64&, trap: u8&) -> i32;
}

extern "libpen-aot-callback.so" {
    fn init_callback(argc: i32, argv: u64) = "goose_init";
    fn exit_callback() = "goose_exit";
}

fn invoke(handle: u64, name: const u8[:], bits: u64, sites: bool = false, metered: bool = false) -> bool {
    if sites { let _ = aot_site(handle,true); }
    var value: u64 = 0;
    var trap: u8 = 0;
    let status = wtime_aot_call_export(handle,name[0],name.len,bits,value,trap);
    if status != 0 {
        if metered { let _ = trace_counters(handle,AOT_YIELDED,false); }
        if sites && status == 1 {
            let site = aot_site(handle,false);
            if site != 0 {
                var message: u8[>..] = [];
                binary::write_u32le(message,AOT_TRAP_SITE);
                binary::write_u32le(message,site);
                write_stdout(message);
                flush_stdout();
            }
        }
        write_stderr(str("guest ",name," failed, wtime status ",status,", trap ",trap,"\n"));
        return false;
    }
    return true;
}

fn reset(handle: u64, flags: i64) -> bool {
    if (flags & AOT_PEN_RESET) != 0 { return invoke(handle,"pen:reset",0); }
    return (flags & AOT_RESET) == 0 || invoke(handle,"squid:reset",0);
}

fn play(handle: u64, flags: i64, state: AotExchange&) -> bool {
    let owned = (flags & AOT_OWNERSHIP) != 0;
    if owned && !invoke(handle,"squid:ownership_enter",0) { return false; }
    if !reset(handle,flags) { return false; }
    if (flags & AOT_SQUID) != 0 {
        let entry = if state.tracing { "main_trace" } else { "main" };
        if !invoke(handle,entry,state.capability,(flags&AOT_TRAPS) != 0,state.metered) { return false; }
    } else if !invoke(handle,"pen:main",0) { return false; }
    if state.stopped == 0 || state.busy != 0 { return false; }
    if owned && !invoke(handle,"squid:ownership_leave",0) { return false; }
    if (flags & AOT_FINISH) != 0 && !invoke(handle,"squid:finish_invocation",0) { return false; }
    if !reset(handle,flags) { return false; }
    return !owned || (invoke(handle,"squid:ownership_leave",2) && reset(handle,flags));
}

fn main() {
    prepare_worker();
    if arg_count() != 2 || wtime_aot_abi_version() != 1 || wtime_aot_import_count() == 0 {
        write_stderr("expected wtime library API 1 and game exchange imports\n"); exit(2);
    }
    let argv = args();
    let flags,valid = parse_int(argv[1]);
    if !valid { exit(2); }
    init_callback(0,0);
    let lib = dlopen("libpen-aot-callback.so\0"[0],2);
    if lib == 0 { exit(2); }
    let callback = dlsym(lib,"pen_guest_exchange\0"[0]);
    if callback == 0 { exit(2); }
    var state = AotExchange { capability: 0, imports: wtime_aot_import_count(), seconds: (flags >> 8) as u32 };
    state.tracing = (flags&AOT_SYSTEMS) != 0;
    state.metered = (flags&AOT_METERED) != 0;
    let _ = alarm(state.seconds);
    if (flags & AOT_SQUID) != 0 { state.capability = 1; }
    var trap: u8 = 0;
    let handle = wtime_aot_new(state,callback,MAX_MEM_PAGES as u64,trap);
    if handle == 0 {
        if trap == 22 {
            var message: u8[>..] = [];
            binary::write_u32le(message,AOT_UNSUPPORTED_CPU);
            write_stdout(message);
            flush_stdout();
        } else {
            write_stderr(str("guest instantiate failed, trap ",trap,"\n"));
        }
        exit(1);
    }
    let ok = play(handle,flags,state);
    wtime_aot_drop(handle);
    exit_callback();
    let _ = dlclose(lib);
    if !ok { exit(1); }
}
