// Operating system bindings for a goosew bundled-host module translated by
// wtime-aot. Arguments are scalar lanes of wtime's 16-byte Wasm values.
// Builders and slices never point into guest memory.
import os;
import std;
import developer;
import checkout_host;
import guest_compiler;
import build_mode;
import binary;
import decimal;
import player_stamp;
import launch;
import transport;
import codec;
import delivery;
import worker_pool;

extern fn wt_load(dst: u8&, src: u64, n: i64);
extern fn wt_store(dst: u64, src: const u8&, n: i64);
extern fn wt_reserve(ctx: u64, control: u64, bytes: i64) -> u64;
extern fn wt_length(ctx: u64) -> u64;
extern fn split_exponent(value: f64, exponent: i32&) -> f64 = "frexp";
extern fn scale_exponent(value: f64, exponent: i32) -> f64 = "ldexp";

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

fn numbers(view: AddressSpace, name: const u8[:], slots: u64[10]&) -> u8 {
    var bytes: u8[>..] = [];
    if name == "frexp" {
        var exponent: i32 = 0;
        slots[0] = binary::bits_of_f64(split_exponent(binary::f64_of_bits(slots[0]),exponent));
        binary::write_u32le(bytes,exponent as! u32);
        if !store_slice(view,slots[2],bytes) { return 2; }
        return 0;
    }
    if name == "ldexp" {
        slots[0] = binary::bits_of_f64(scale_exponent(binary::f64_of_bits(slots[0]),slots[2] as! i32));
        return 0;
    }
    let digits = name == "gs_f64_digits";
    let printed = name == "print_f32" || name == "print_f64";
    if !digits && !printed && name != "format_f32" && name != "format_f64" {
        write_stderr(str("unsupported process import ",name,"\n")); return 1;
    }
    let value = if printed || digits { slots[0] } else { slots[2] };
    let mode: i64 = if digits { 2 } else if name == "print_f32" || name == "format_f32" { 0 } else { 1 };
    let result = decimal::render(value,mode) { index,byte => bytes.push(byte as! u8) };
    if printed { write_stdout(bytes); return 0; }
    if digits {
        if result == 0 { slots[0] = 0; return 0; }
        let length = min(slots[4], (result & 255) as u64);
        if !store_slice(view,slots[2],bytes[..length as i64]) { return 2; }
        bytes.clear();
        binary::write_i64le(bytes,result>>8);
        if !store_slice(view,slots[6],bytes) { return 2; }
        slots[0] = length;
    } else {
        if !store_slice(view,slots[0],bytes) { return 2; }
        slots[0] = bytes.len as u64;
    }
    return 0;
}

fn process_import(view: AddressSpace, name: const u8[:], s: u64[10]&) -> u8 {
    var path: u8[>..] = [];
    var buf: u8[>..] = [];
    if name == "gs_os_arg_count" { s[0] = desktop.ends.len as u64; }
    else if name == "gs_os_clock_ns" {
        let now=clock_ns();
        const if BUILD_CLI { if watchers.owner.len!=0 || watchers.game.active { watcher_check(now); } }
        if delivery.background { poll_delivery(now); }
        s[0] = now as u64;
    }
    else if name == "gs_os_time_ns" { s[0] = time_ns() as u64; }
    else if name == "gs_os_sleep_ms" { sleep_ms(s[0] as! i64); const if BUILD_CLI { if watchers.owner.len!=0 { watcher_check(clock_ns()); } } }
    else if name == "gs_os_random_bytes" {
        if !contains(view,s[0],s[2]) || s[2]>0x7fff_ffff { return 2; }
        buf.resize(s[2] as i64,0);
        let ok = random_bytes(buf[..]);
        if ok && !store_slice(view,s[0],buf) { return 2; }
        s[0]=flag(ok);
    }
    else if name == "gs_os_random_u64" { s[0] = random_seed(); }
    else if name == "gs_os_flush_stdout" {
        const if BUILD_CLI { if !launch_flush() { return 1; } }
        flush_stdout();
    }
    else if name == "exit" {
        const if BUILD_CLI { dev_end(s[0] as! i64); }
        else { stop_player(s[0] as! i64); }
    }
    else if name == "newline" { write_stdout("\n"); }
    else if name == "print_i64" { write_stdout(str(s[0] as! i64)); }
    else if name == "print_u64" { write_stdout(str(s[0])); }
    else if name == "print_bool" { write_stdout(if s[0] == 0 { "false" } else { "true" }); }
    else if name == "gs_os_arg" {
        player_arg(s[0] as! i64,buf);
        if !append_slice(view,s[2],buf) { return 2; }
    } else if name == "gs_os_read_stdin_max" {
        var ok = false;
        const if BUILD_CLI { ok = launch_read(buf,s[2] as! i64); }
        else { ok = player_read(buf,s[2] as! i64); }
        if !append_slice(view,s[0],buf) { return 2; }
        s[0] = flag(ok);
    } else if name == "write" || name == "abort" || (name.len >= 6 && name[..6] == "gs_os_") {
        if !read_slice(view,s[0],s[2],path) { return 2; }
        // The worker opens only the private module and numbered jobs,
        // and atomically publishes its numbered result in the same folder.
        if pool.child_root.len>0 && (name=="gs_os_read_file" || name=="gs_os_write_file_atomic") {
            if contains(path,'/') || contains(path,92 as u8) || contains(path,0 as u8) { return 1; }
            let child=str(pool.child_root,"/",path);
            path.clear();
            path.append(child);
        }
        if name=="gs_os_write_stdout" && delivery.sending {
            delivery.request.append(path);
        } else if name=="gs_os_write_stdout" {
            const if BUILD_CLI {
                if dev_host.pending { dev_host.request.append(path); return 0; }
            }
            if desktop.connected {
                desktop.active=-1;
                if !device_write(desktop.process,path) { return 1; }
            } else { write_stdout(path); }
        } else if name == "write" { write_stdout(path); }
        else if name == "gs_os_write_stderr" { write_stderr(path); }
        else if name == "abort" { write_stderr(str(path," at line ",s[4],"\n")); return 1; }
        else if name == "gs_os_file_exists" { s[0] = flag(player_file_exists(path)); }
        else if name == "gs_os_remove_file" { s[0] = flag(delete_file(path)); }
        else if name == "gs_os_is_dir" { s[0] = flag(is_dir(path)); }
        else if name == "gs_os_make_dir" { s[0] = flag(make_dir(path)); }
        else if name == "gs_os_remove_dir" { s[0] = flag(delete_dir(path)); }
        else if name == "gs_os_realpath" {
            if !canonical(path,buf) || buf.len as u64 >= s[6] { s[0] = 0xffffffffffffffff; }
            else {
                if !store_slice(view,s[4],buf) { return 2; }
                s[0]=buf.len as u64;
            }
        }
        else if name == "gs_os_read_file_range" {
            let count = read_file(path,s[4] as! i64,s[6] as! i64,buf);
            if !append_slice(view,s[8],buf) { return 2; }
            s[0] = count as! u64;
        } else if name == "gs_os_read_file" || name == "gs_os_list_dir" || name == "gs_os_getenv" {
            var ok = false;
            if name == "gs_os_read_file" { ok = read_file(path,buf); }
            else if name == "gs_os_getenv" {
                const if BUILD_CLI { ok = dev_environment(path,buf); }
                else { ok = player_env(path,buf); }
            } else { ok = list_dir(path,buf); }
            if !append_slice(view,s[4],buf) { return 2; }
            s[0] = flag(ok);
        } else {
            if !read_slice(view,s[4],s[6],buf) { return 2; }
            if name == "gs_os_write_file" {
                const if BUILD_CLI { s[0] = flag(developer_write(path,buf)); }
                else { s[0] = flag(player_write(path,buf)); }
            }
            else if name == "gs_os_write_file_atomic" { s[0] = flag(write_file_atomic(path,buf)); }
            else if name == "gs_os_append_file" { s[0] = flag(recording_append(path,buf)); }
            else if name == "gs_os_rename_file" { s[0] = flag(rename_file(path,buf)); }
            else { return 1; }
        }
    } else { return numbers(view,name,s); }
    return 0;
}

export fn wt_import(ctx:u64, base:u64, bytes:u64, field:u64, n:i64, slot:u64[10]&, argc:i64) -> u8 {
    if n <= 0 || n > 64 || argc < 0 || argc > 5 { return 1; }
    var name: u8[64] = [0;64];
    wt_load(name[0],field,n);
    return process_import(AddressSpace {ctx:ctx,base:base,length:bytes},name[..n],slot);
}

fn main() {
    const if BUILD_CLI { dev_start(); }
    else { display_build(); start_player(); }
}
