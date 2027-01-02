// Gather. Session protocol v2, portable pen:guest/1 arena ABI.
import packets from "../../pen-goose/src";
import packets.math_ext;
import arena;
import binary;
import math;
import std;

extern fn exchange(pointer: i32) -> i32 = "exchange";

// Snapshot layout: version, player xy, score, high and low seed words,
// three gem positions, direction mask, elapsed seconds.
var world: f32[14] = [0.0;14];
var seed: u32 = 0;
var answer: f32[2+PACKET_HEADER_FLOATS+45*SPRITE_FLOATS] = [0.0;2+PACKET_HEADER_FLOATS+45*SPRITE_FLOATS];

fn place() -> f32 {
    seed ^= seed << 13;
    seed ^= seed >> 17;
    seed ^= seed << 5;
    return 0.1+0.8*((seed >> 8) as f32)/16777216.0;
}

fn create() {
    world[0] = 1.0; world[1] = 0.5; world[2] = 0.5; world[3] = 0.0;
    seed = 0x2545f491;
    for i in 6..12 { world[i] = place(); }
    world[12] = 0.0; world[13] = 0.0;
}

fn whole(n: f32, limit: f32) -> bool {
    return n >= 0.0 && n < limit && (n as! u32) as f32 == n;
}

fn restore(values: const f32[:]) -> bool {
    if values.len != 14 || values[0] != 1.0 || !whole(values[3],16777216.0) ||
       !whole(values[4],65536.0) || !whole(values[5],65536.0) || !whole(values[12],16.0) { return false; }
    for value in values { if !is_finite(value) { return false; } }
    for value,i in values { world[i] = value; }
    seed = ((world[4] as! u32)<<16) | (world[5] as! u32);
    return true;
}

fn direction(code: f32) -> u32 {
    if code == KEY_ARROW_LEFT as f32 || code == 97.0 { return 1; }
    if code == KEY_ARROW_RIGHT as f32 || code == 100.0 { return 2; }
    if code == KEY_ARROW_UP as f32 || code == 119.0 { return 4; }
    if code == KEY_ARROW_DOWN as f32 || code == 115.0 { return 8; }
    return 0;
}

fn step(input: const f32[:]) {
    var held = world[12] as! u32;
    let count = input[3] as! i64;
    assert(count >= 0 && count <= 100000 && input.len >= 5+count*EVENT_FLOATS);
    for i in count {
        let at = 5+i*EVENT_FLOATS;
        let key = direction(input[at+1]);
        if input[at] == EV_KEY_DOWN as f32 { held |= key; }
        if input[at] == EV_KEY_UP as f32 { held &= ~key; }
        if input[at] == EV_FOCUS_LOST as f32 { held = 0; }
    }
    world[12] = held as f32;
    let seconds = clamp(input[0],0.0,0.1);
    world[13] += seconds;
    let dx = ((held>>1)&1) as f32 - (held&1) as f32;
    let dy = ((held>>3)&1) as f32 - ((held>>2)&1) as f32;
    let length = sqrt(dx*dx+dy*dy);
    if length > 0.0 {
        world[1] = clamp(world[1]+dx/length*0.45*seconds,0.035,0.965);
        world[2] = clamp(world[2]+dy/length*0.45*seconds,0.035,0.965);
    }
    for i in 3 {
        let at = 6+2*i;
        let x = world[1]-world[at];
        let y = world[2]-world[at+1];
        if sqrt(x*x+y*y) < 0.06 {
            world[3] += 1.0;
            world[at] = place();
            world[at+1] = place();
        }
    }
}

fn draw(width: f32, height: f32) -> i64 {
    let side = min(width,height)*0.9;
    let left = (width-side)/2.0;
    let top = (height-side)/2.0;
    var at = 2+PACKET_HEADER_FLOATS;
    fn square(x: f32, y: f32, size: f32, r: f32, g: f32, b: f32, roundness: f32) {
        let w = size*side;
        answer[at+LANE_SPRITE_X] = left+x*side-w/2.0;
        answer[at+LANE_SPRITE_Y] = top+y*side-w/2.0;
        answer[at+LANE_SPRITE_WIDTH] = w;
        answer[at+LANE_SPRITE_HEIGHT] = w;
        answer[at+LANE_SPRITE_U1] = 1.0;
        answer[at+LANE_SPRITE_V1] = 1.0;
        answer[at+LANE_SPRITE_COLOR] = r;
        answer[at+LANE_SPRITE_COLOR+1] = g;
        answer[at+LANE_SPRITE_COLOR+2] = b;
        answer[at+LANE_SPRITE_COLOR+3] = 1.0;
        answer[at+LANE_SPRITE_PARAMETERS] = roundness;
        at += SPRITE_FLOATS;
    }
    square(0.5,0.5,1.0,0.11,0.14,0.2,0.04);
    for i in 3 {
        let pulse: f32 = 1.0+0.15*(sin_pure((world[13]*4.0+(i as f32)*2.1) as f64) as! f32);
        square(world[6+2*i],world[7+2*i],0.05*pulse,1.0,0.78,0.25,1.0);
    }
    square(world[1],world[2],0.07,0.3,0.85,0.95,0.3);
    let marks = min(40,world[3] as! i64);
    for i in marks { square(0.04+(i as f32)*0.024,0.04,0.016,0.95,0.95,0.95,1.0); }
    let packet = answer[2..2+PACKET_HEADER_FLOATS];
    for i in packet.len { packet[i] = 0.0; }
    packet[HDR_MAGIC] = PACKET_MAGIC;
    packet[HDR_SCHEMA] = 1.0;
    packet[HDR_SPRITE_COUNT] = (5+marks) as f32;
    for i in 4 {
        packet[HDR_VIEW+i*5] = 1.0;
        packet[HDR_PROJECTION+i*5] = 1.0;
        packet[HDR_SHADOW_VIEW+i*5] = 1.0;
    }
    packet[HDR_CLEAR+0] = 0.04;
    packet[HDR_CLEAR+1] = 0.05;
    packet[HDR_CLEAR+2] = 0.08;
    packet[HDR_CLEAR+3] = 1.0;
    packet[HDR_LIGHT_DIRECTION + 1] = -1.0;
    packet[HDR_LIGHT_COLOR+0] = 1.0;
    packet[HDR_LIGHT_COLOR+1] = 1.0;
    packet[HDR_LIGHT_COLOR+2] = 1.0;
    packet[HDR_FOG_HEIGHT] = 1.0;
    packet[HDR_FOG_NOISE_SCALE] = 16.0;
    packet[HDR_FOG_ALBEDO+0] = 1.0;
    packet[HDR_FOG_ALBEDO+1] = 1.0;
    packet[HDR_FOG_ALBEDO+2] = 1.0;
    packet[HDR_FOG_SUN] = 1.0;
    packet[HDR_FOG_AMBIENT] = 1.0;
    packet[HDR_EXPOSURE_MIN] = -6.0;
    packet[HDR_EXPOSURE_MAX] = 6.0;
    packet[HDR_EXPOSURE_BRIGHTEN] = 3.0;
    packet[HDR_EXPOSURE_DARKEN] = 1.0;
    packet[HDR_EXPOSURE_LOW] = 0.1;
    packet[HDR_EXPOSURE_HIGH] = 0.9;
    packet[HDR_EXPOSURE_RANGE_LOW] = -10.0;
    packet[HDR_EXPOSURE_RANGE_HIGH] = 6.0;
    packet[HDR_EXPOSURE_TARGET] = 0.18;
    packet[HDR_GRADE_CONTRAST] = 1.0;
    packet[HDR_GRADE_PIVOT] = 0.18;
    packet[HDR_GRADE_SATURATION] = 1.0;
    packet[HDR_GRADE_GAMMA+0] = 1.0;
    packet[HDR_GRADE_GAMMA+1] = 1.0;
    packet[HDR_GRADE_GAMMA+2] = 1.0;
    packet[HDR_GRADE_GAIN+0] = 1.0;
    packet[HDR_GRADE_GAIN+1] = 1.0;
    packet[HDR_GRADE_GAIN+2] = 1.0;
    packet[HDR_GRADE_LUT_WEIGHT] = 1.0;
    packet[HDR_GRADE_VIGNETTE_RADIUS] = 0.5;
    packet[HDR_MOTION_BLUR_MAX_RADIUS] = 0.05;
    packet[HDR_MOTION_BLUR_SAMPLES] = 8.0;
    packet[HDR_DOF_MAX_BLUR] = 0.025;
    packet[HDR_QUALITY_MSAA] = 1.0;
    packet[HDR_QUALITY_SCALE] = 1.0;
    packet[HDR_QUALITY_FILTERING] = 1.0;
    return at-1;
}

fn respond(op: f32, payload: const f32[:]) -> i64 {
    answer[1] = op;
    if op == 1.0 { create(); return 1; }
    if op == 2.0 && payload.len >= 5 {
        step(payload);
        return draw(payload[1],payload[2]);
    }
    if op == 3.0 {
        world[4] = (seed>>16) as f32;
        world[5] = (seed&65535) as f32;
        for value,i in world { answer[2+i] = value; }
        return 15;
    }
    if op == 4.0 && restore(payload) { return 1; }
    if op == 7.0 {
        answer[1] = 4670544.0; answer[2] = 2.0; answer[3] = 1.0; answer[4] = 0.0;
        return 4;
    }
    answer[1] = -1.0;
    return 1;
}

fn main() {
    create();
    var count: i64 = 4;
    answer[1] = 4670544.0; answer[2] = 2.0; answer[3] = 1.0; answer[4] = 0.0;
    while true {
        answer[0] = binary::f32_of_bits(count as u32);
        let received = exchange(address(answer));
        assert(received == address(request));
        let n = input_count();
        if n < 2 || request[2] == 0.0 { return; }
        count = respond(request[2],request[3..n+1]);
    }
}
