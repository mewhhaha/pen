// Read the trap word only while the export is stopped. The memory base
// can change during a call, so reacquire it before reading the result.
import wasm_vm;

extern "./guest.so" {
    fn wtime_aot_mem_data(handle: u64, addr: u64&, len: u64&);
}

extern "libc.so.6" {
    fn site_read(dst: u32&, src: u64, n: u64) -> u64 = "memcpy";
    fn site_write(dst: u64, src: const u32&, n: u64) -> u64 = "memcpy";
}

fn aot_site(handle: u64,clear: bool) -> u32 {
    var base: u64 = 0;
    var size: u64 = 0;
    wtime_aot_mem_data(handle,base,size);
    var site: u32 = 0;
    if base != 0 && size >= (TRAP_SITE_OFFSET+4) as u64 {
        let p = base+(TRAP_SITE_OFFSET as u64);
        if clear { let _ = site_write(p,site,4); }
        else { let _ = site_read(site,p,4); }
    }
    return site;
}
