// The session owns game time. A device may wait for a refresh, but
// polling it (including an early poll during overlap) never ticks the game.
import os;
import math_ext;

struct GameClock {
    last: i64 = 0,
    due: i64 = 0,
}

fn live_seconds(clock: GameClock&, reset: bool, paused: bool) -> f64 {
    let now = clock_ns();
    let last = clock.last;
    clock.last = if paused { 0 } else { now };
    if reset { return 0.0; }
    if paused { return 1.0/60.0; }
    if last == 0 { return 0.0; }
    return ((now-last) as f64)/1000000000.0;
}

// The page already waits for a repaint between polls. Keep the last
// picture until the preceding recorded interval has passed, leaving
// input and transport controls live during a long frame.
fn replay_ready(clock: GameClock&, seconds: f32) -> bool {
    let now = clock_ns();
    if now < clock.due { return false; }
    if clock.due == 0 { clock.due = now; }
    if is_finite_f32(seconds) && seconds > 0.0 && seconds <= 60.0 {
        clock.due += ((seconds as f64)*1000000000.0+0.5) as! i64;
    }
    return true;
}

fn pace_input(clock: GameClock&, seconds: f32) {
    // Drop the wall clock anchor on a discontinuity. A long suspended
    // recording still delivers its original elapsed lane to the game.
    if !is_finite_f32(seconds) || seconds <= 0.0 || seconds > 60.0 {
        clock.due = clock_ns();
        return;
    }
    let now = clock_ns();
    if clock.due == 0 { clock.due = now; }
    clock.due += ((seconds as f64)*1000000000.0+0.5) as! i64;
    let wait = clock.due-now;
    if wait >= 500000 { sleep_ms((wait+500000)/1000000); }
}
