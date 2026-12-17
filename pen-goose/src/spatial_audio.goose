// Source placement in listener space. Distance, direction and obstruction
// affect the direct signal. Reflections receive the pre-pan mono signal.
import std;
import math;
import math_ext;
import packets;
import protocol;
import audio_dsp;
import resample;
import rooms;

struct PanGains {
    left: f32 = 1.0, right: f32 = 1.0, rightward: bool = false,
}

struct HeadFilter {
    delay: i64 = 0, fraction: f32 = 0.0, alpha: f64 = 1.0, low: f64 = 0.0,
    samples: f32[64] = [0.0; 64],
}

struct Binaural {
    active: bool = false, cursor: i64 = 0,
    left: HeadFilter = HeadFilter {}, right: HeadFilter = HeadFilter {},
}

fn head_response(f: HeadFilter&, delay: f64, amount: f64) {
    f.delay = floor(delay) as! i64;
    f.fraction = (delay-f.delay) as! f32;
    if amount < 1e-4 { f.alpha = 1.0; return; }
    let hz = 18000.0*pow_pure(1600.0/18000.0,min_f64(1.0,amount));
    f.alpha = clamp_f64(1.0-exp_pure(-TAU*hz/MIX_RATE),0.01,1.0);
}

fn binaural_update(h: Binaural&, pos: Vec3, azimuth: f64) {
    let lateral = clamp_f64(sin_pure(azimuth),-1.0,1.0);
    // azimuth has already been folded into [-pi/2, pi/2].
    let delay = clamp_f64((0.0875/343.0)*(lateral+azimuth)*MIX_RATE,-56.0,56.0);
    let rear = 0.25*clamp_f64(pos.z/max_f64(1e-6,v3_len(pos)),0.0,1.0);
    head_response(h.left,max_f64(0.0,delay),max_f64(0.0,lateral)+rear);
    head_response(h.right,max_f64(0.0,-delay),max_f64(0.0,-lateral)+rear);
}

fn ear_sample(f: HeadFilter&, w: i64, v: f32) -> f32 {
    f.samples[w] = v;
    let a = (w+64-f.delay)&63;
    let b = (a+63)&63;
    let x = f.samples[a]*(1.0-f.fraction)+f.samples[b]*f.fraction;
    f.low += f.alpha*(x-f.low);
    if abs_f64(f.low) < 1e-30 { f.low = 0.0; }
    return f.low as! f32;
}

struct Placement {
    enabled: bool = false,
    model: i64 = DISTANCE_MODEL_INVERSE,
    reference: f64 = 1.0, far: f64 = 10000.0, rolloff: f64 = 1.0,
    inner: f64 = PI, outer: f64 = PI, outer_gain: f64 = 0.0,
    velocity: Vec3 = Vec3 {0.0,0.0,0.0}, ear_velocity: Vec3 = Vec3 {0.0,0.0,0.0},
    factor: f64 = 0.0, wet_scale: f32 = 1.0,
    position: Glide[3] = [Glide {}; 3], orientation: Glide[3] = [Glide {}; 3],
    doppler: Glide = Glide {}, obstruction: Glide = Glide {},
    settled: bool = false, pan: PanGains = PanGains {}, gain: f32 = 1.0,
    head: Binaural = Binaural {},
}

fn distance_gain(v: const Placement&, d: f64) -> f64 {
    let r = v.reference;
    if v.model == DISTANCE_MODEL_LINEAR {
        let near = min_f64(r,v.far);
        let far = max_f64(r,v.far);
        let k = min_f64(1.0,v.rolloff);
        if near == far { return 1.0-k; }
        return 1.0-k*(clamp_f64(d,near,far)-near)/(far-near);
    }
    if r == 0.0 { return 0.0; }
    if v.model == DISTANCE_MODEL_EXPONENTIAL { return pow_pure(max_f64(d,r)/r,-v.rolloff); }
    return r/(r+v.rolloff*(max_f64(d,r)-r));
}

// Dot products between packet vectors are f32 operations. Angles, lengths
// and per-sample smoothing use f64.
fn ear_dot(a: Vec3, b: Vec3) -> f64 {
    let x = (a.x*b.x) as! f32;
    let y = (a.y*b.y) as! f32;
    let z = (a.z*b.z) as! f32;
    return (x+y+z) as f64;
}

fn cone_gain(v: const Placement&, pos: Vec3, direction: Vec3, distance: f64) -> f64 {
    if v.inner == PI && v.outer == PI { return 1.0; }
    let scale = distance*v3_len(direction);
    if scale == 0.0 { return 1.0; }
    let c = clamp_f64(-ear_dot(pos,direction)/scale,-1.0,1.0);
    let angle = atan2_pure(sqrt(1.0-c*c),c);
    if angle <= v.inner { return 1.0; }
    if angle >= v.outer { return v.outer_gain; }
    let t = (angle-v.inner)/(v.outer-v.inner);
    return 1.0-t+v.outer_gain*t;
}

fn doppler_ratio(v: const Placement&, pos: Vec3) -> f32 {
    let d = v3_len(pos);
    if v.factor <= 0.0 || d < 1e-5 { return 1.0; }
    let axis = v3_scale(pos,1.0/d);
    let ear = clamp_f64(v3_dot(v.ear_velocity,axis)*v.factor,-308.7,308.7);
    let src = clamp_f64(v3_dot(v.velocity,axis)*v.factor,-308.7,308.7);
    return clamp_f64((343.0+ear)/(343.0+src),0.25,4.0) as! f32;
}

fn ear_normal(a: Vec3) -> Vec3 {
    let n = v3_len(a);
    if n == 0.0 { return a; }
    return v3(((a.x/n) as! f32),((a.y/n) as! f32),((a.z/n) as! f32));
}

fn local_audio(v: Vec3, right: Vec3, up: Vec3, forward: Vec3) -> Vec3 {
    return v3(ear_dot(v,right),ear_dot(v,up),-ear_dot(v,forward));
}

fn set_vector(g: Glide[:], v: Vec3, start: bool) {
    glide_to(g[0],v.x,start); glide_to(g[1],v.y,start); glide_to(g[2],v.z,start);
}

fn step_vector(g: Glide[:], k: f64) -> Vec3 {
    return v3(glide_step(g[0],k),glide_step(g[1],k),glide_step(g[2],k));
}

fn find_panner(p: const f32[:], lay: const PacketLayout&, voice: i64, sound: i64) -> i64 {
    for i in p[HDR_PANNER_COUNT] as i64 {
        let at = lay.panners_start+i*PANNER_FLOATS;
        let id = p[at+LANE_PANNER_VOICE] as i64;
        if id > 0 && voice == id { return at; }
        if id == 0 && sound >= 0 && p[at+LANE_PANNER_SOUND] == sound { return at; }
    }
    return -1;
}

fn set_placement(v: Placement&, p: const f32[:], space: const Acoustics&, zones: const f32[:]) -> f64 {
    let fresh = !v.enabled;
    v.enabled = true;
    v.settled = false;
    let ear = space.ear;
    let right = ear_normal(v3_cross(ear.forward,ear.up));
    let forward = ear_normal(ear.forward);
    let up = v3_cross(right,forward);
    let source = audio_point(p,LANE_PANNER_POSITION);
    let pos = local_audio(v3_sub(source,ear.position),right,up,forward);
    let orientation = local_audio(audio_point(p,LANE_PANNER_ORIENTATION),right,up,forward);
    set_vector(v.position,pos,fresh);
    set_vector(v.orientation,orientation,fresh);
    v.velocity = local_audio(audio_point(p,LANE_PANNER_VELOCITY),right,up,forward);
    v.ear_velocity = local_audio(ear.velocity,right,up,forward);
    v.model = p[LANE_PANNER_DISTANCE_MODEL] as i64;
    v.reference = max_f64(0.0,p[LANE_PANNER_REF_DISTANCE]);
    let far = p[LANE_PANNER_MAX_DISTANCE] as f64;
    v.far = if far > 0.0 { far } else { 10000.0 };
    v.rolloff = max_f64(0.0,p[LANE_PANNER_ROLLOFF]);
    v.inner = abs_f64(p[LANE_PANNER_CONE_INNER])*PI/360.0;
    v.outer = abs_f64(p[LANE_PANNER_CONE_OUTER])*PI/360.0;
    v.outer_gain = clamp_f64(p[LANE_PANNER_CONE_OUTER_GAIN],0.0,1.0);
    v.factor = clamp_f64(p[LANE_PANNER_DOPPLER],0.0,4.0);
    let doppler = doppler_ratio(v,pos);
    glide_to(v.doppler,doppler,fresh);
    let hrtf = p[LANE_PANNER_HRTF] == 1.0;
    if v.head.active != hrtf { v.head = Binaural { active: hrtf }; }
    let portal,wet = room_at_source(space,source,p[LANE_PANNER_ZONE],zones);
    v.wet_scale = wet;
    let amount = 1.0-(1.0-clamp_f64(p[LANE_PANNER_OCCLUSION],0.0,1.0))*(1.0-(portal as f64));
    glide_to(v.obstruction,(1.0-0.85*amount) as! f32,fresh);
    if amount <= 1e-4 { return AUDIO_OPEN as f64; }
    return (20000.0*pow_pure(0.02,amount)) as! f32;
}

fn spatial_step(v: Placement&, mono: bool, glide: f64, first: bool) {
    if v.settled { return; }
    let pos = step_vector(v.position,glide);
    let dir = step_vector(v.orientation,glide);
    // Folding the back hemisphere preserves left/right pan. The separate
    // head filter still sees the sign of z for signals behind the listener.
    let az = atan2_pure(pos.x,abs_f64(pos.z));
    let angle = if mono { (az+HALF_PI)*0.5 } else if az <= 0.0 { az+HALF_PI } else { az };
    v.pan = PanGains { cos_pure(angle) as! f32,sin_pure(angle) as! f32,az > 0.0 };
    let d = v3_len(pos);
    v.gain = (distance_gain(v,d)*cone_gain(v,pos,dir,d)) as! f32;
    v.doppler.target = doppler_ratio(v,pos);
    if first && v.head.active { binaural_update(v.head,pos,az); }
    v.settled = true;
    for i in 3 {
        if v.position[i].value != v.position[i].target ||
           v.orientation[i].value != v.orientation[i].target { v.settled = false; }
    }
}
