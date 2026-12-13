// Listener and source membership in the packet's axis-aligned reverb zones.
import std;
import math;
import math_ext;
import packets;
import protocol;

struct Ear {
    position: Vec3 = Vec3 {0.0,0.0,0.0},
    forward: Vec3 = Vec3 {0.0,0.0,-1.0},
    up: Vec3 = Vec3 {0.0,1.0,0.0},
    velocity: Vec3 = Vec3 {0.0,0.0,0.0},
}

fn audio_point(p: const f32[:], at: i64) -> Vec3 { return v3(p[at],p[at+1],p[at+2]); }

fn camera_position(p: const f32[:], i: i64) -> f64 {
    let a = audio_point(p,HDR_VIEW+4*i);
    let scale = v3_dot(a,a);
    if scale == 0.0 { return 0.0; }
    return -v3_dot(a,audio_point(p,HDR_VIEW+12))/scale;
}

fn listener(p: const f32[:], layout: const PacketLayout&) -> Ear {
    if p[HDR_LISTENER_COUNT] == 1.0 {
        let i = layout.listener_start;
        return Ear { audio_point(p,i+LANE_LISTENER_POSITION), audio_point(p,i+LANE_LISTENER_FORWARD),
                     audio_point(p,i+LANE_LISTENER_UP), audio_point(p,i+LANE_LISTENER_VELOCITY) };
    }
    let i = HDR_VIEW;
    return Ear {
        position: v3(camera_position(p,0),camera_position(p,1),camera_position(p,2)),
        forward: v3(-p[i+2],-p[i+6],-p[i+10]),
        up: v3(p[i+1],p[i+5],p[i+9]),
    };
}

const ACOUSTICS_TAG: f32 = 65004.0;
const ACOUSTIC_TAPS: i64 = 16;

struct EarlyTap {
    delay: f32 = 0.0, pan: f32 = 0.0,
    low: f32 = 0.0, mid: f32 = 0.0, high: f32 = 0.0,
}

struct Room {
    decay: f32 = 0.0, damping: f32 = 0.0,
    traced: bool = false, predelay: f32 = 0.0,
    early: f32 = 0.0, late: f32 = 0.0, outdoor: f32 = 0.0,
    count: i64 = 0, taps: EarlyTap[ACOUSTIC_TAPS] = [EarlyTap {}; ACOUSTIC_TAPS],
    energy: f32 = 0.0, delay: f32 = 0.0, pan: f32 = 0.0,
    width: f32 = 0.0, brightness: f32 = 0.0,
}

// The last complete acoustic extension overrides the listener's ordinary
// room. Source wet levels and portals still come from the individual zones.
fn traced_room(r: Room&, p: const f32[:], extensions: i64) {
    var at = extensions+2;
    var start: i64 = 0; var end: i64 = 0;
    while at < p.len {
        let n = p[at+1] as i64;
        if p[at] == ACOUSTICS_TAG && n >= 7 { start = at+2; end = start+n; }
        at += n+2;
    }
    if start == 0 { return; }
    let v = p[start..end];
    r.traced = true;
    r.decay = if v[0] > 0.0 { clamp_f32(v[0],0.15,6.0) } else { 0.0 };
    r.damping = clamp_f32(v[1],0.0,1.0);
    r.predelay = clamp_f32(v[2],0.002,0.15);
    r.early = clamp_f32(v[3],0.0,2.0);
    r.late = clamp_f32(v[4],0.0,2.0);
    r.outdoor = clamp_f32(v[5],0.0,1.0);
    let num = floor(clamp_f64(v[6],0.0,ACOUSTIC_TAPS)+0.5) as! i64;
    let available = (v.len-7)/5;
    r.count = if num <= available { num } else { available };
    var low: f32 = 0.0; var high: f32 = 0.0;
    for i in r.count {
        let j = 7+5*i;
        let tap = EarlyTap { clamp_f32(v[j],0.0005,0.25),clamp_f32(v[j+1],-1.0,1.0),
                             clamp_f32(v[j+2],0.0,2.0),clamp_f32(v[j+3],0.0,2.0),clamp_f32(v[j+4],0.0,2.0) };
        r.taps[i] = tap;
        let g: f32 = (tap.low+tap.mid+tap.high)/3.0;
        r.energy += g;
        r.delay += g*tap.delay;
        r.pan += g*tap.pan;
        r.width += g*(abs_f64(tap.pan) as! f32);
        low += tap.low;
        high += tap.high;
    }
    let inv: f32 = if r.energy > 1e-4 { 1.0/r.energy } else { 0.0 };
    r.delay *= inv; r.pan *= inv; r.width *= inv;
    r.brightness = high/(low+1e-4);
}

struct Acoustics {
    ear: Ear = Ear {},
    room: Room = Room {},
    zones: i64 = 0,
    weights: f64[MAX_REVERB_ZONES] = [0.0; MAX_REVERB_ZONES],
}

fn room_weight(pos: Vec3, zone: const f32[:]) -> f64 {
    let v = v3_sub(pos,audio_point(zone,LANE_REVERB_ZONE_POSITION));
    let h = audio_point(zone,LANE_REVERB_ZONE_HALF_EXTENTS);
    let dist = v3_len(v3(max_f64(0.0,abs_f64(v.x)-max_f64(0.0,h.x)),
                         max_f64(0.0,abs_f64(v.y)-max_f64(0.0,h.y)),
                         max_f64(0.0,abs_f64(v.z)-max_f64(0.0,h.z))));
    if dist <= 0.0 { return 1.0; }
    let width = zone[LANE_REVERB_ZONE_BLEND] as f64;
    if width <= 1e-6 || dist >= width { return 0.0; }
    let t = 1.0-dist/width;
    return t*t*(3.0-2.0*t);
}

fn room_at_listener(p: const f32[:], layout: const PacketLayout&) -> Acoustics {
    let decay = max_f64(0.0,p[HDR_REVERB_DECAY]);
    let damping = clamp_f64(p[HDR_REVERB_DAMPING],0.0,1.0);
    var mix = Acoustics { ear: listener(p,layout), zones: p[HDR_REVERB_ZONE_COUNT] as i64 };
    let fallback = if decay > 0.0 { decay } else { 1.5 };
    var weight = 0.0;
    var time_s = 0.0;
    var damp = 0.0;
    for i in mix.zones {
        let zone = p[layout.reverb_start+i*REVERB_ZONE_FLOATS..];
        let w = room_weight(mix.ear.position,zone);
        mix.weights[i] = w;
        weight += w;
        let z = zone[LANE_REVERB_ZONE_DECAY];
        time_s += w*(if z > 0.0 { clamp_f64(z,0.15,6.0) } else { fallback });
        damp += w*clamp_f64(zone[LANE_REVERB_ZONE_DAMPING],0.0,1.0);
    }
    if weight <= 1e-6 { mix.room = Room { decay: decay as! f32,damping: damping as! f32 }; }
    else {
        let base = max_f64(0.0,1.0-weight);
        mix.room = Room { decay: ((time_s+base*fallback)/(weight+base)) as! f32,
                          damping: ((damp+base*damping)/(weight+base)) as! f32 };
    }
    traced_room(mix.room,p,layout.extras_end);
    return mix;
}

fn room_at_source(space: const Acoustics&, pos: Vec3, assigned: f32, zones: const f32[:]) -> f32, f32 {
    var portal = 0.0;
    var weight = 0.0;
    var wet = 0.0;
    for i in space.zones {
        let z = zones[i*REVERB_ZONE_FLOATS..];
        let id = z[LANE_REVERB_ZONE_ID];
        let w = if assigned == 0.0 { room_weight(pos,z) } else if assigned == id { 1.0 } else { 0.0 };
        weight += w;
        let gain = z[LANE_REVERB_ZONE_WET];
        wet += w*(if gain > 0.0 { min_f64(2.0,gain) } else { 1.0 });
        if id != 0.0 {
            portal = max_f64(portal,abs_f64(space.weights[i]-w)*clamp_f64(z[LANE_REVERB_ZONE_PORTAL_ATTENUATION],0.0,1.0));
        }
    }
    let base = max_f64(0.0,1.0-weight);
    return portal as! f32,((wet+base)/(weight+base)) as! f32;
}

fn room_changed(a: const Room&, b: const Room&) -> bool {
    if a.traced != b.traced || abs_f64(a.decay-b.decay) > 0.08 || abs_f64(a.damping-b.damping) > 0.05 {
        return true;
    }
    if !a.traced { return (a.decay > 0.0) != (b.decay > 0.0); }
    // A slowly changing ray sample should not continually restart the tail.
    return abs_f64(a.predelay-b.predelay) > 0.006 || abs_f64(a.early-b.early) > 0.08 ||
           abs_f64(a.late-b.late) > 0.08 || abs_f64(a.outdoor-b.outdoor) > 0.08 ||
           abs_f64(a.count-b.count) > 2.0 || abs_f64(a.energy-b.energy) > 0.12 ||
           abs_f64(a.delay-b.delay) > 0.006 || abs_f64(a.pan-b.pan) > 0.18 ||
           abs_f64(a.width-b.width) > 0.16 || abs_f64(a.brightness-b.brightness) > 0.18;
}
