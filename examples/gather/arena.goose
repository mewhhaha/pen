import binary;

// The linker lowers address to the low word of a Wasm32 Goose slice.
// Reserve one request at the maximum number of five-lane input events.
extern fn address(values: f32[:]) -> i32 = "address";
var request: f32[500100] = [0.0;500100];

export fn allocate(bytes: i32) -> i32 {
    if bytes < 4 || bytes > request.len*4 { return 0; }
    return address(request);
}

fn input_count() -> i64 {
    let count = binary::bits_of_f32(request[0]) as i64;
    assert(count < request.len);
    return count;
}
