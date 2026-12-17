import native_library;
// Optional Steamworks flat API from the SDL process. Keep native handles
// and callback memory here. The player exchanges only copied service data.
import std;
import os;
import binary;
import packets;
import protocol;
import window_wire;

import steam_native;
import steam_debug;
import steam_workshop;

extern "libsteam_api.so" {
    fn SteamAPI_RestartAppIfNecessary(app: u32) -> u8;
    fn SteamAPI_InitFlat(error: u8&) -> i32;
    fn SteamAPI_Shutdown();
    fn SteamAPI_GetHSteamPipe() -> i32;
    fn SteamAPI_ManualDispatch_Init();
    fn SteamAPI_ManualDispatch_RunFrame(pipe: i32);
    fn SteamAPI_ManualDispatch_GetNextCallback(pipe: i32, msg: u8&) -> u8;
    fn SteamAPI_ManualDispatch_FreeLastCallback(pipe: i32);
    fn SteamAPI_SteamUserStats_v013() -> u64;
    fn SteamAPI_SteamFriends_v018() -> u64;
    fn SteamAPI_ISteamFriends_SetRichPresence(friends: u64, key: const u8&, value: const u8&) -> u8;
    fn SteamAPI_ISteamFriends_ClearRichPresence(friends: u64);
}

struct SteamDevice {
    input: SteamInput = SteamInput {},
    lib: u64 = 0,
    stats: u64 = 0,
    friends: u64 = 0,
    pipe: i32 = 0,
    dirty: bool = false,
    urgent: bool = false,
    stored: i64 = 0,
    debug: SteamDebug = SteamDebug {},
}

fn steam_symbols(lib: u64) -> bool {
    return steam_symbol(lib,"SteamAPI_InitFlat") &&
           steam_symbol(lib,"SteamAPI_Shutdown") &&
           steam_symbol(lib,"SteamAPI_GetHSteamPipe") &&
           steam_symbol(lib,"SteamAPI_ManualDispatch_Init") &&
           steam_symbol(lib,"SteamAPI_ManualDispatch_RunFrame") &&
           steam_symbol(lib,"SteamAPI_ManualDispatch_GetNextCallback") &&
           steam_symbol(lib,"SteamAPI_ManualDispatch_FreeLastCallback") &&
           steam_symbol(lib,"SteamAPI_SteamUserStats_v013") &&
           steam_symbol(lib,"SteamAPI_SteamFriends_v018") &&
           steam_symbol(lib,"SteamAPI_ISteamUserStats_SetAchievement") &&
           steam_symbol(lib,"SteamAPI_ISteamUserStats_ClearAchievement") &&
           steam_symbol(lib,"SteamAPI_ISteamUserStats_SetStatInt32") &&
           steam_symbol(lib,"SteamAPI_ISteamUserStats_SetStatFloat") &&
           steam_symbol(lib,"SteamAPI_ISteamUserStats_GetStatInt32") &&
           steam_symbol(lib,"SteamAPI_ISteamUserStats_GetStatFloat") &&
           steam_symbol(lib,"SteamAPI_ISteamUserStats_StoreStats") &&
           steam_symbol(lib,"SteamAPI_ISteamFriends_SetRichPresence") &&
           steam_symbol(lib,"SteamAPI_ISteamFriends_ClearRichPresence");
}

fn steam_library() -> u64 {
    let name = "libsteam_api.so\0";
    return dlopen(name[0],2);
}

// Only accept unambiguous app IDs. The SDK may read the development
// override from the working directory in preference to the environment.
fn steam_app(requested: i64) -> i64 {
    var app: u8[>..] = [];
    var file: u8[>..] = [];
    var id = requested;
    if env("SteamAppId",app) {
        let active,ok = parse_int(app);
        if !ok || (id != 0 && id != active) { return 0; }
        id = active;
    }
    if file_exists("steam_appid.txt") {
        if read_file("steam_appid.txt",0,64,file) <= 0 || file.len >= 64 { return 0; }
        let override,ok = parse_int(trim(file));
        if !ok || (id != 0 && id != override) { return 0; }
        id = override;
    }
    if id <= 0 || id == 480 || id > 0xffffffff { return 0; }
    return id;
}

// The launcher asks before it starts a session or opens a display.
fn steam_restart() {
    var app: u8[>..] = [];
    if !env("PEN_STEAM_APP_ID",app) { return; }
    let id,ok = parse_int(app);
    if !ok || id <= 0 || steam_app(id) != id { return; }
    let lib = steam_library();
    if lib == 0 { return; }
    if steam_symbol(lib,"SteamAPI_RestartAppIfNecessary") && SteamAPI_RestartAppIfNecessary(id as u32) != 0 {
        write_stdout("restarted\n");
    }
    let _ = dlclose(lib);
}

fn steam_init(s: SteamDevice&, workshop: Workshop&) {
    var app: u8[>..] = [];
    var game: u8[>..] = [];
    var enable: u8[>..] = [];
    let debug = env("PEN_STEAM_DEBUG",s.debug.plan);
    if env("PEN_STEAM",enable) {
        if enable[..] != "1" { return; }
    } else if !debug && (!env("SteamAppId",app) || !env("SteamGameId",game) || game[..] != app[..]) { return; }
    if steam_app(0) == 0 { return; }
    // Goose resolves an extern on first use. Check the complete interface
    // before initialization so an older or missing SDK leaves play intact.
    let lib = steam_library();
    if lib == 0 {
        if debug { write_stderr("PEN_STEAM_DEBUG: Steam library unavailable\n"); }
        return;
    }
    var error: u8[1024] = [0;1024];
    if !steam_symbols(lib) || SteamAPI_InitFlat(error[0]) != 0 {
        if debug { write_stderr("PEN_STEAM_DEBUG: no achievements or stats without Steam\n"); }
        let _ = dlclose(lib);
        return;
    }
    s.stats = SteamAPI_SteamUserStats_v013();
    s.friends = SteamAPI_SteamFriends_v018();
    s.pipe = SteamAPI_GetHSteamPipe();
    if s.stats == 0 || s.friends == 0 || s.pipe == 0 {
        SteamAPI_Shutdown();
        let _ = dlclose(lib);
        return;
    }
    SteamAPI_ManualDispatch_Init();
    s.lib = lib;
    steam_input_init(s.input,lib);
    workshop_init(workshop,lib);
    if debug { debug_init(s.debug,lib); }
    s.stored = clock_ns();
}

fn steam_store(s: SteamDevice&) {
    if SteamAPI_ISteamUserStats_StoreStats(s.stats) == 0 { write_stderr("Steam: storing stats failed\n"); }
    s.dirty = false;
    s.urgent = false;
    s.stored = clock_ns();
}

fn steam_shutdown(s: SteamDevice&, workshop: Workshop&) {
    if s.lib == 0 { return; }
    if s.dirty { steam_store(s); }
    if s.input.api != 0 { let _ = SteamAPI_ISteamInput_Shutdown(s.input.api); }
    SteamAPI_Shutdown();
    for job in workshop.jobs { workshop_cleanup(job); }
    let _ = dlclose(s.lib);
    s.lib = 0;
}

fn steam_frame(s: SteamDevice&, workshop: Workshop&) -> bool {
    if s.lib == 0 { return false; }
    SteamAPI_ManualDispatch_RunFrame(s.pipe);
    var overlay = false;
    var msg: u8[24] = [0;24];
    while SteamAPI_ManualDispatch_GetNextCallback(s.pipe,msg[0]) != 0 {
        // CallbackMsg_t has the same field offsets across 64-bit desktops.
        // GameOverlayActivated_t starts with the active byte. The SDK
        // releases the payload at FreeLastCallback.
        if binary::u32le(msg,4) == 331 && binary::u32le(msg,16) >= 1 {
            let ptr = binary::u64le(msg,8);
            if ptr != 0 {
                var active: u8 = 0;
                let _ = steam_copy(active,ptr,1);
                if active != 0 { overlay = true; }
            }
        }
        if binary::u32le(msg,4) == 1101 && binary::u32le(msg,16) >= 20 {
            let ptr = binary::u64le(msg,8);
            if ptr != 0 { debug_stats(s.debug,ptr); }
        }
        if binary::u32le(msg,4) == 703 && binary::u32le(msg,16) >= 16 {
            let ptr = binary::u64le(msg,8);
            if ptr != 0 { workshop_callback(workshop,s.pipe,ptr); }
        }
        SteamAPI_ManualDispatch_FreeLastCallback(s.pipe);
    }
    let changed,urgent = debug_run(s.debug,s.lib,s.stats);
    if changed { s.dirty = true; }
    if urgent { s.urgent = true; }
    if s.dirty && (s.urgent || clock_ns()-s.stored >= 60000000000) { steam_store(s); }
    return overlay;
}

fn steam_call(s: SteamDevice&, op: i64, a: f32, values: const f32[:], glyph: u8[>..]&) -> i64, f32 {
    if s.lib == 0 { return SERVICE_STATUS_UNAVAILABLE,0.0; }
    if op == STEAM_OP_STATUS { return SERVICE_STATUS_OK,1.0; }
    if op >= STEAM_OP_COUNT { return SERVICE_STATUS_UNKNOWN,0.0; }
    if op > STEAM_OP_INPUT_PANEL { return SERVICE_STATUS_UNAVAILABLE,0.0; }
    if op == STEAM_OP_CLEAR_PRESENCE {
        SteamAPI_ISteamFriends_ClearRichPresence(s.friends);
        return SERVICE_STATUS_OK,0.0;
    }
    var end = values.len;
    if op == STEAM_OP_SET_PRESENCE {
        let count,valid = whole_nonneg(a);
        end = if valid { min(count,values.len) } else { 0 };
    }
    var name: u8[>..] = [];
    codepoints_to_utf8(values[..end],name);
    for b in name { if b == 0 { return SERVICE_STATUS_FAILED,0.0; } }
    name.push(0);
    if op >= STEAM_OP_INPUT_ACTION_SET { return steam_input_request(s.input,op,name,glyph); }
    if op == STEAM_OP_SET_PRESENCE {
        var text: u8[>..] = [];
        codepoints_to_utf8(values[end..],text);
        for b in text { if b == 0 { return SERVICE_STATUS_FAILED,0.0; } }
        text.push(0);
        if SteamAPI_ISteamFriends_SetRichPresence(s.friends,name[0],text[0]) != 0 {
            return SERVICE_STATUS_OK,0.0;
        }
        return SERVICE_STATUS_FAILED,0.0;
    }
    var integer: i32 = 0;
    var decimal: f32 = 0.0;
    if op == STEAM_OP_GET_STAT {
        if SteamAPI_ISteamUserStats_GetStatInt32(s.stats,name[0],integer) != 0 {
            return SERVICE_STATUS_OK,integer as f32;
        }
        if SteamAPI_ISteamUserStats_GetStatFloat(s.stats,name[0],decimal) != 0 {
            return SERVICE_STATUS_OK,decimal;
        }
        return SERVICE_STATUS_FAILED,0.0;
    }
    var changed = false;
    var result = a;
    if op == STEAM_OP_UNLOCK_ACHIEVEMENT {
        changed = SteamAPI_ISteamUserStats_SetAchievement(s.stats,name[0]) != 0;
        result = 1.0;
    } else if op == STEAM_OP_CLEAR_ACHIEVEMENT {
        changed = SteamAPI_ISteamUserStats_ClearAchievement(s.stats,name[0]) != 0;
        result = 0.0;
    } else if op == STEAM_OP_SET_STAT_FLOAT {
        changed = SteamAPI_ISteamUserStats_SetStatFloat(s.stats,name[0],a) != 0;
    } else {
        if !is_finite_f32(a) || a < -16777216.0 || a > 16777216.0 ||
           ((a as! i32) as f32) != a { return SERVICE_STATUS_FAILED,0.0; }
        var n = a as! i32;
        if op == STEAM_OP_ADD_STAT {
            if SteamAPI_ISteamUserStats_GetStatInt32(s.stats,name[0],integer) == 0 {
                return SERVICE_STATUS_FAILED,0.0;
            }
            n = max(-2147483648,min(2147483647,(integer as i64)+(n as i64))) as! i32;
            result = n as f32;
        }
        changed = SteamAPI_ISteamUserStats_SetStatInt32(s.stats,name[0],n) != 0;
    }
    if !changed { return SERVICE_STATUS_FAILED,0.0; }
    s.dirty = true;
    if op == STEAM_OP_UNLOCK_ACHIEVEMENT || op == STEAM_OP_CLEAR_ACHIEVEMENT { s.urgent = true; }
    return SERVICE_STATUS_OK,result;
}

fn steam_request(s: SteamDevice&, workshop: Workshop&, bytes: u8[>..]&) -> bool {
    if !read_exact(bytes,12) { return false; }
    let op = binary::u32le(bytes,0) as i64;
    let a = binary::f32_of_bits(binary::u32le(bytes,4));
    let count = binary::u32le(bytes,8) as i64;
    if count > MAX_SERVICE_DATA || !read_exact(bytes,count*4) { return false; }
    var values: f32[>..] = [];
    for i in count { values.push(binary::f32_of_bits(binary::u32le(bytes,i*4))); }
    var text: u8[>..] = [];
    var scene: u8[>..] = [];
    var status = SERVICE_STATUS_UNAVAILABLE;
    var result: f32 = 0.0;
    if op >= STEAM_OP_WORKSHOP_PUBLISH && op <= STEAM_OP_WORKSHOP_USE {
        if !read_exact(bytes,16) { return false; }
        var job = WorkshopJob { epoch: binary::u32le(bytes,0), request: binary::u32le(bytes,4) };
        let b = binary::f32_of_bits(binary::u32le(bytes,8));
        let n = binary::u32le(bytes,12) as i64;
        if n > WORKSHOP_SCENE_LIMIT || !read_exact(scene,n) { return false; }
        status,result = workshop_request(workshop,job,op,a,b,values,text,scene);
    } else {
        status,result = steam_call(s,op,a,values,text);
    }
    bytes.clear();
    binary::write_u32le(bytes,status as u32);
    binary::write_u32le(bytes,binary::bits_of_f32(result));
    binary::write_u32le(bytes,text.len as u32);
    bytes.append(text);
    if op == STEAM_OP_WORKSHOP_USE {
        binary::write_u32le(bytes,scene.len as u32);
        bytes.append(scene);
    }
    write_stdout(bytes);
    flush_stdout();
    return true;
}

// Optional Steam Input v006. Digital and analog data are native return
// records. Keep the field offsets of the packed SDK structs (0, 4, 8, 12).
struct DigitalSample {
    state: u8,
    active: u8,
}

struct AnalogSample {
    mode: i32,
    x: f32,
    y: f32,
    active: u8,
}

extern "libsteam_api.so" {
    fn SteamAPI_SteamInput_v006() -> u64;
    fn SteamAPI_ISteamInput_Init(api: u64, manual: u8) -> u8;
    fn SteamAPI_ISteamInput_Shutdown(api: u64) -> u8;
    fn SteamAPI_ISteamInput_SetInputActionManifestFilePath(api: u64, path: const u8&) -> u8;
    fn SteamAPI_ISteamInput_RunFrame(api: u64, reserved: u8);
    fn SteamAPI_ISteamInput_GetConnectedControllers(api: u64, handles: u64&) -> i32;
    fn SteamAPI_ISteamInput_GetActionSetHandle(api: u64, name: const u8&) -> u64;
    fn SteamAPI_ISteamInput_ActivateActionSet(api: u64, controller: u64, set: u64);
    fn SteamAPI_ISteamInput_GetDigitalActionHandle(api: u64, name: const u8&) -> u64;
    fn SteamAPI_ISteamInput_GetAnalogActionHandle(api: u64, name: const u8&) -> u64;
    fn SteamAPI_ISteamInput_GetDigitalActionData(api: u64, controller: u64, action: u64) -> DigitalSample;
    fn SteamAPI_ISteamInput_GetAnalogActionData(api: u64, controller: u64, action: u64) -> AnalogSample;
    fn SteamAPI_ISteamInput_GetDigitalActionOrigins(api: u64, controller: u64, set: u64, action: u64, out: i32&) -> i32;
    fn SteamAPI_ISteamInput_GetAnalogActionOrigins(api: u64, controller: u64, set: u64, action: u64, out: i32&) -> i32;
    fn SteamAPI_ISteamInput_GetGlyphForActionOrigin_Legacy(api: u64, origin: i32) -> u64;
    fn SteamAPI_ISteamInput_ShowBindingPanel(api: u64, controller: u64) -> u8;
}

struct SteamSource {
    action: u64 = 0,
    digital: bool = false,
    vertical: bool = false,
}

struct SteamInput {
    api: u64 = 0,
    set: u64 = 0,
    declared: bool[MAX_ACTIONS] = [false;MAX_ACTIONS],
    sources: SteamSource[MAX_ACTIONS] = [SteamSource {};MAX_ACTIONS],
}

fn steam_input_symbols(lib: u64) -> bool {
    return steam_symbol(lib,"SteamAPI_SteamInput_v006") &&
           steam_symbol(lib,"SteamAPI_ISteamInput_Init") &&
           steam_symbol(lib,"SteamAPI_ISteamInput_Shutdown") &&
           steam_symbol(lib,"SteamAPI_ISteamInput_SetInputActionManifestFilePath") &&
           steam_symbol(lib,"SteamAPI_ISteamInput_RunFrame") &&
           steam_symbol(lib,"SteamAPI_ISteamInput_GetConnectedControllers") &&
           steam_symbol(lib,"SteamAPI_ISteamInput_GetActionSetHandle") &&
           steam_symbol(lib,"SteamAPI_ISteamInput_ActivateActionSet") &&
           steam_symbol(lib,"SteamAPI_ISteamInput_GetDigitalActionHandle") &&
           steam_symbol(lib,"SteamAPI_ISteamInput_GetAnalogActionHandle") &&
           steam_symbol(lib,"SteamAPI_ISteamInput_GetDigitalActionData") &&
           steam_symbol(lib,"SteamAPI_ISteamInput_GetAnalogActionData") &&
           steam_symbol(lib,"SteamAPI_ISteamInput_GetDigitalActionOrigins") &&
           steam_symbol(lib,"SteamAPI_ISteamInput_GetAnalogActionOrigins") &&
           steam_symbol(lib,"SteamAPI_ISteamInput_GetGlyphForActionOrigin_Legacy") &&
           steam_symbol(lib,"SteamAPI_ISteamInput_ShowBindingPanel");
}

fn steam_input_init(s: SteamInput&, lib: u64) {
    if !steam_input_symbols(lib) { return; }
    let api = SteamAPI_SteamInput_v006();
    if api == 0 || SteamAPI_ISteamInput_Init(api,0) == 0 { return; }
    s.api = api;
    var file: u8[>..] = [];
    if env("PEN_STEAM_INPUT_MANIFEST",file) && file.len > 0 {
        file.push(0);
        if SteamAPI_ISteamInput_SetInputActionManifestFilePath(api,file[0]) == 0 {
            write_stderr("Steam Input: cannot load action manifest\n");
        }
    }
}

fn steam_controllers(api: u64, handles: u64[:]) -> i64 {
    let count = SteamAPI_ISteamInput_GetConnectedControllers(api,handles[0]);
    return max(0,min(16,count as i64));
}

fn steam_input_request(s: SteamInput&, op: i64, name: const u8[:], glyph: u8[>..]&) -> i64,f32 {
    if s.api == 0 { return SERVICE_STATUS_UNAVAILABLE,0.0; }
    var controllers: u64[16] = [0;16];
    let count = steam_controllers(s.api,controllers);
    if op == STEAM_OP_INPUT_ACTION_SET {
        let handle = SteamAPI_ISteamInput_GetActionSetHandle(s.api,name[0]);
        if handle == 0 { return SERVICE_STATUS_FAILED,0.0; }
        s.set = handle;
        for i in count { SteamAPI_ISteamInput_ActivateActionSet(s.api,controllers[i],s.set); }
        if count > 0 { return SERVICE_STATUS_OK,count as f32; }
    }
    if count == 0 { return SERVICE_STATUS_UNAVAILABLE,0.0; }
    let first = controllers[0];
    if op == STEAM_OP_INPUT_PANEL {
        if SteamAPI_ISteamInput_ShowBindingPanel(s.api,first) != 0 { return SERVICE_STATUS_OK,1.0; }
        return SERVICE_STATUS_FAILED,0.0;
    }
    var origins: i32[8] = [0;8];
    let digital = SteamAPI_ISteamInput_GetDigitalActionHandle(s.api,name[0]);
    var found: i32 = 0;
    if digital != 0 {
        found = SteamAPI_ISteamInput_GetDigitalActionOrigins(s.api,first,s.set,digital,origins[0]);
    } else {
        let analog = SteamAPI_ISteamInput_GetAnalogActionHandle(s.api,name[0]);
        if analog != 0 {
            found = SteamAPI_ISteamInput_GetAnalogActionOrigins(s.api,first,s.set,analog,origins[0]);
        }
    }
    if found < 1 { return SERVICE_STATUS_FAILED,0.0; }
    let path = SteamAPI_ISteamInput_GetGlyphForActionOrigin_Legacy(s.api,origins[0]);
    if path == 0 { return SERVICE_STATUS_FAILED,0.0; }
    let size = steam_length(path,MAX_SERVICE_DATA as u64) as i64;
    if size >= MAX_SERVICE_DATA { return SERVICE_STATUS_FAILED,0.0; }
    glyph.resize(size,0);
    if size > 0 { let _ = steam_copy(glyph[0],path,size as u64); }
    return SERVICE_STATUS_OK,0.0;
}

fn steam_source(api: u64, kind: i64, name: u8[>..]&) -> SteamSource {
    if api == 0 || name.len == 0 { return SteamSource {}; }
    for b in name { if b == 0 { return SteamSource {}; } }
    let n = name.len;
    name.push(0);
    if kind == 0 {
        let button = SteamAPI_ISteamInput_GetDigitalActionHandle(api,name[0]);
        if button != 0 { return SteamSource { action: button, digital: true }; }
    } else if n > 2 && name[n-2] == '.' && (name[n-1] == 'x' || name[n-1] == 'y') {
        name[n-2] = 0;
        let stick = SteamAPI_ISteamInput_GetAnalogActionHandle(api,name[0]);
        name[n-2] = '.';
        if stick != 0 { return SteamSource { action: stick, vertical: name[n-1] == 'y' }; }
    }
    let axis = SteamAPI_ISteamInput_GetAnalogActionHandle(api,name[0]);
    if axis != 0 || kind == 0 { return SteamSource { action: axis }; }
    return SteamSource { action: SteamAPI_ISteamInput_GetDigitalActionHandle(api,name[0]), digital: true };
}

fn steam_bind(s: SteamInput&, bytes: u8[>..]&) -> bool {
    if !read_exact(bytes,12) { return false; }
    let slot = binary::u32le(bytes,0) as i64;
    let kind = binary::u32le(bytes,4) as i64;
    let n = binary::u32le(bytes,8) as i64;
    if slot >= MAX_ACTIONS || n > 4*MAX_SERVICE_DATA || !read_exact(bytes,n) { return false; }
    s.sources[slot] = steam_source(s.api,kind,bytes);
    s.declared[slot] = true;
    return true;
}

fn steam_input_frame(s: SteamInput&, events: EventRecord[>..]&) {
    if s.api == 0 { return; }
    SteamAPI_ISteamInput_RunFrame(s.api,0);
    var controllers: u64[16] = [0;16];
    let count = steam_controllers(s.api,controllers);
    if s.set != 0 {
        for i in count { SteamAPI_ISteamInput_ActivateActionSet(s.api,controllers[i],s.set); }
    }
    for i in MAX_ACTIONS {
        let source = s.sources[i];
        if !s.declared[i] { continue; }
        var best: f32 = 0.0;
        for c in count {
            if source.action == 0 { break; }
            if source.digital {
                let v = SteamAPI_ISteamInput_GetDigitalActionData(s.api,controllers[c],source.action);
                if v.active != 0 && v.state != 0 { best = 1.0; break; }
            } else {
                let v = SteamAPI_ISteamInput_GetAnalogActionData(s.api,controllers[c],source.action);
                let read = if source.vertical { v.y } else { v.x };
                if v.active != 0 && is_finite_f32(read) && abs(read) > abs(best) { best = read; }
            }
        }
        // Send the current value even while paused. The AOT player combines
        // it with held buttons and emits only transitions into the recording.
        events.push(ev_make(EV_ACTION,i as f32,best,INPUT_DEVICE_STEAM as f32,0.0));
    }
}
