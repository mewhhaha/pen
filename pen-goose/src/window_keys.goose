// Translate SDL2 scancodes and logical key symbols to protocol keys.
import packets;

fn button_code(scan: i32, key: i32) -> f32 {
    if scan >= 58 && scan <= 69 { return (KEY_F1 + scan - 58) as f32; }
    if scan >= 73 && scan <= 82 {
        let codes: i64[10] = [KEY_INSERT,KEY_HOME,KEY_PAGE_UP,KEY_DELETE,KEY_END,
            KEY_PAGE_DOWN,KEY_ARROW_RIGHT,KEY_ARROW_LEFT,KEY_ARROW_DOWN,KEY_ARROW_UP];
        return codes[scan-73] as f32;
    }
    if scan >= 224 && scan <= 231 {
        let codes: i64[4] = [KEY_CONTROL,KEY_SHIFT,KEY_ALT,KEY_META];
        return codes[scan%4] as f32;
    }
    if scan == 40 || scan == 88 { return KEY_ENTER as f32; }
    if scan == 41 { return KEY_ESCAPE as f32; }
    if scan == 42 { return KEY_BACKSPACE as f32; }
    if scan == 43 { return KEY_TAB as f32; }
    if key >= 97 && key <= 122 { return (key-32) as f32; }
    if key > 0 && key <= 65535 { return key as f32; }
    return 0.0;
}
