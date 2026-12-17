import engine from "../platform/native";
// One game per platform instance. The first message is a Wasm module,
// followed by complete Session Protocol 2 requests. Each message starts
// with its little-endian u32 byte count. Replies add a u32 page count.
import std;
import os;
import binary;
import wasm_vm;
import wasm_dec;
import guest;
import protocol;
import recording;
import packets;

var program = PenSession {};
var module_data = WasmModule {};
var machine = WasmVm {};
var incoming: u8[>..] = [];
var outgoing: u8[>..] = [];

fn read_bytes(n: i64) -> bool {
    incoming.clear();
    while incoming.len < n {
        let before = incoming.len;
        if !read_stdin(incoming, n - before) || incoming.len == before { return false; }
    }
    return incoming.len == n;
}

fn receive() -> bool {
    if !read_bytes(4) { return false; }
    let size = mem_r32(incoming, 0) as i64;
    // A frame can include a full state after its header and five-lane events.
    let limit = if program.alive { (2 + FRAME_HEADER_FLOATS + MAX_EVENTS * 5 + MAX_STATE_FLOATS) * 4 } else { 268435456 };
    if size < 8 || size > limit || !read_bytes(size) { return false; }
    if !program.alive {
        // This embeddable module uses only its two streams. Keep filesystem
        // and process-launch imports out of the embedding contract.
        return decode_game(program,module_data,incoming) && bind_game_exports(program,module_data) &&
               open_interpreter(program,module_data,machine) && accept_handshake(program);
    }
    if size % 4 != 0 { return false; }
    program.req_buf.clear();
    for i in size / 4 {
        program.req_buf.push(binary::f32_of_bits(mem_r32(incoming, i*4)));
    }
    let accepted = program.req_buf[0];
    let op, valid = whole_nonneg(program.req_buf[1]);
    if !valid || op > OP_LOAD_SCENE || (accepted != 0.0 && accepted != 1.0) { return false; }
    return exchange_interpreted(program, module_data, machine, op);
}

export fn exchange() -> i32 {
    if !receive() {
        write_stderr("pen-goose: invalid session message or guest failure: ");
        write_stderr(program.err);
        write_stderr("\n");
        return -1;
    }
    if !program.alive { return 0; }
    outgoing.clear();
    rec_put_u32(outgoing, (program.raw_resp.len * 4) as! u32);
    rec_put_u32(outgoing, (machine.mem.len / 65536) as! u32);
    for v in program.raw_resp { rec_put_u32(outgoing, binary::bits_of_f32(v)); }
    write_stdout(outgoing);
    flush_stdout();
    return 1;
}

// A browser calls exchange from its event loop. The native AOT worker
// stays in this loop, with no filesystem or environment permissions.
fn main() {
    if arg_count() < 2 { return; }
    while true {
        let status = exchange();
        if status == 0 { return; }
        if status < 0 { exit(1); }
    }
}
