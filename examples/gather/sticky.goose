// Tap an arrow to hold it. Tap it again or press a different arrow to release.
import packets from "../../pen-goose/src";
import binary;
import arena;

var held: f32 = 0.0;
var answer: f32[500003] = [0.0;500003];

export fn frame(pointer: i32) -> i32 {
    assert(pointer == address(request));
    let n = input_count();
    var count: i64 = 0;
    if n >= 6 && request[6] >= 0.0 && request[6] <= 100000.0 && (request[6] as! i64)*5+6 <= n {
        for i in (request[6] as! i64) {
            let at = 7+5*i;
            let tag = request[at];
            let key = request[at+1];
            if key < KEY_ARROW_LEFT as f32 || key > KEY_ARROW_DOWN as f32 { continue; }
            let dest = 3+count*5;
            if tag == EV_KEY_DOWN as f32 {
                if held == key { held = 0.0; continue; }
                if held != 0.0 {
                    answer[dest] = EV_KEY_UP as f32;
                    answer[dest+1] = held;
                    count += 1;
                }
                held = key;
            } else if tag == EV_KEY_UP as f32 && held == key {
                answer[dest] = EV_KEY_DOWN as f32;
                answer[dest+1] = key;
                count += 1;
            }
        }
    }
    answer[0] = binary::f32_of_bits((2+count*5) as u32);
    answer[1] = 1.0;
    answer[2] = count as f32;
    return address(answer);
}

fn main() {}
