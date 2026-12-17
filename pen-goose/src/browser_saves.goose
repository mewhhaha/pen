// Browser saves use the same path-scoped slots and unmodified GDEVSAVE
// payloads as pen-web. Only explicit saves and final shutdown wait for a
// write to commit. Each periodic slot can have one write in flight.
import os;
import std;
import guest;
import packets;
import sha256;

extern fn page_save_read(name: const u8[:], bytes: u8[:]) -> i32 = "pen_save_read";
extern fn page_save_write(name: const u8[:], bytes: const u8[:]) -> bool = "pen_save_write";
extern fn page_save_queue(name: const u8[:], bytes: const u8[:]) = "pen_save_queue";
extern fn page_save_status(name: const u8[:]) -> i32 = "pen_save_status";

fn read_page_save(name: const u8[:], schema: i64, state: f32[>..]&) -> bool {
    var bytes: u8[>..] = [];
    let size = page_save_read(name,bytes) as i64;
    if size <= 0 || size > MAX_STATE_FLOATS*4+96 { return false; }
    bytes.resize(size,0);
    if page_save_read(name,bytes) != size { return false; }
    var err: u8[>..] = [];
    let saved,ok = decode_save_file(bytes,state,err);
    if ok && saved == schema { return true; }
    state.clear();
    write_stderr(str("warning: unreadable or incompatible save ",name,"\n"));
    return false;
}

fn write_page_save(name: const u8[:], schema: i64, state: const f32[:]) -> bool {
    var bytes: u8[>..] = [];
    encode_save_file(schema,state,bytes);
    return page_save_write(name,bytes);
}

struct PageSlot {
    dirty: bool = false,
    queued: bool = false,
    hash: u64 = 0,
}

struct PageSaves {
    previous: i64 = 0,
    game: PageSlot = PageSlot {},
    tools: PageSlot = PageSlot {},
}

fn page_save_due(slot: PageSlot&, name: const u8[:]) -> bool {
    let status = page_save_status(name);
    if status < 0 { slot.queued = false; slot.dirty = true; }
    return status != 0 && slot.dirty;
}

fn keep_page_save(slot: PageSlot&, name: const u8[:], schema: i64, state: const f32[:]) {
    slot.dirty = false;
    var hash = fnv1a_init() ^ (schema as u64);
    for value in state { hash = fnv1a_lane(hash,value); }
    if slot.queued && slot.hash == hash { return; }
    var bytes: u8[>..] = [];
    encode_save_file(schema,state,bytes);
    page_save_queue(name,bytes);
    slot.hash = hash;
    slot.queued = true;
}
