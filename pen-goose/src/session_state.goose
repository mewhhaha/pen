import wasm_dec;

root struct PenSession {
    aot_slot: i64 = 0,
    aot_pipe: u8[>..] = [],
    aot_bytes: u8[>..] = [],
    aot_fresh: bool = true,
    alive: bool = false,
    abi_kind: i64 = ABI_NONE,
    main_func: i64 = -1,
    alloc_func: i64 = -1,
    reset_func: i64 = -1,
    finish_func: i64 = -1,
    leave_func: i64 = -1,
    schema: i64 = 0,
    has_scenes: bool = false,
    published: bool = true,
    restore_note: u8[>..] = [],
    err: u8[>..] = [],
    req_buf: f32[>..] = [],
    raw_resp: f32[>..] = [],
}
