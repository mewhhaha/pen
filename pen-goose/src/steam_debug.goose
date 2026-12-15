// Optional desktop diagnostics. SDK pointers and callback payloads stay
// in the device process, including for commands that read remote files.
import os;
import std;
import binary;
import version;
import math_ext;
import steam_native;
import steam_workshop;

extern "libsteam_api.so" {
    fn SteamAPI_ISteamUserStats_SetAchievement(stats: u64, name: const u8&) -> u8;
    fn SteamAPI_ISteamUserStats_ClearAchievement(stats: u64, name: const u8&) -> u8;
    fn SteamAPI_ISteamUserStats_SetStatInt32(stats: u64, name: const u8&, value: i32) -> u8;
    fn SteamAPI_ISteamUserStats_SetStatFloat(stats: u64, name: const u8&, value: f32) -> u8;
    fn SteamAPI_ISteamUserStats_GetStatInt32(stats: u64, name: const u8&, value: i32&) -> u8;
    fn SteamAPI_ISteamUserStats_GetStatFloat(stats: u64, name: const u8&, value: f32&) -> u8;
    fn SteamAPI_ISteamUserStats_StoreStats(stats: u64) -> u8;
    fn SteamAPI_SteamUser_v023() -> u64;
    fn SteamAPI_ISteamUser_GetSteamID(user: u64) -> u64;
    fn SteamAPI_ISteamUserStats_GetNumAchievements(stats: u64) -> u32;
    fn SteamAPI_ISteamUserStats_GetAchievementName(stats: u64, index: u32) -> u64;
    fn SteamAPI_ISteamUserStats_GetAchievement(stats: u64, name: const u8&, unlocked: u8&) -> u8;
    fn SteamAPI_ISteamUserStats_ResetAllStats(stats: u64, achievements: u8) -> u8;
    fn SteamAPI_ISteamUtils_IsOverlayEnabled(utils: u64) -> u8;
    fn SteamAPI_SteamRemoteStorage_v016() -> u64;
    fn SteamAPI_ISteamRemoteStorage_IsCloudEnabledForAccount(api: u64) -> u8;
    fn SteamAPI_ISteamRemoteStorage_IsCloudEnabledForApp(api: u64) -> u8;
    fn SteamAPI_ISteamRemoteStorage_GetFileCount(api: u64) -> i32;
    fn SteamAPI_ISteamRemoteStorage_GetFileNameAndSize(api: u64, index: i32, size: i32&) -> u64;
    fn SteamAPI_ISteamRemoteStorage_FileExists(api: u64, name: const u8&) -> u8;
    fn SteamAPI_ISteamRemoteStorage_FileWrite(api: u64, name: const u8&, data: const u8&, size: i32) -> u8;
    fn SteamAPI_ISteamRemoteStorage_FileRead(api: u64, name: const u8&, data: u8&, size: i32) -> i32;
    fn SteamAPI_ISteamRemoteStorage_FileDelete(api: u64, name: const u8&) -> u8;
}

fn debug_name(ptr: u64, out: u8[>..]&) -> bool {
    if ptr == 0 { return false; }
    let n = steam_length(ptr,4096);
    if n == 0 || n >= 4096 { return false; }
    out.resize(n as i64+1,0);
    let _ = steam_copy(out[0],ptr,n+1);
    return true;
}

fn debug_achievements(lib: u64, stats: u64) -> bool {
    if !steam_symbol(lib,"SteamAPI_ISteamUserStats_GetNumAchievements") ||
       !steam_symbol(lib,"SteamAPI_ISteamUserStats_GetAchievementName") ||
       !steam_symbol(lib,"SteamAPI_ISteamUserStats_GetAchievement") { return false; }
    let count = SteamAPI_ISteamUserStats_GetNumAchievements(stats);
    var name: u8[>..] = [];
    for i in count as i64 {
        if !debug_name(SteamAPI_ISteamUserStats_GetAchievementName(stats,i as u32),name) { return false; }
        var flag: u8 = 0;
        let got = SteamAPI_ISteamUserStats_GetAchievement(stats,name[0],flag);
        let state = if got != 0 && flag != 0 { "unlocked" } else { "locked" };
        write_stderr(str("PEN_STEAM_DEBUG: ",name[..name.len-1],": ",state,"\n"));
    }
    return true;
}

fn debug_cloud(lib: u64) -> bool {
    if !steam_symbol(lib,"SteamAPI_SteamRemoteStorage_v016") ||
       !steam_symbol(lib,"SteamAPI_ISteamRemoteStorage_IsCloudEnabledForAccount") ||
       !steam_symbol(lib,"SteamAPI_ISteamRemoteStorage_IsCloudEnabledForApp") ||
       !steam_symbol(lib,"SteamAPI_ISteamRemoteStorage_GetFileCount") ||
       !steam_symbol(lib,"SteamAPI_ISteamRemoteStorage_GetFileNameAndSize") ||
       !steam_symbol(lib,"SteamAPI_ISteamRemoteStorage_FileExists") ||
       !steam_symbol(lib,"SteamAPI_ISteamRemoteStorage_FileWrite") ||
       !steam_symbol(lib,"SteamAPI_ISteamRemoteStorage_FileRead") ||
       !steam_symbol(lib,"SteamAPI_ISteamRemoteStorage_FileDelete") { return false; }
    let api = SteamAPI_SteamRemoteStorage_v016();
    if api == 0 { return false; }
    let account = SteamAPI_ISteamRemoteStorage_IsCloudEnabledForAccount(api) != 0;
    let app = SteamAPI_ISteamRemoteStorage_IsCloudEnabledForApp(api) != 0;
    write_stderr(str("PEN_STEAM_DEBUG: cloud is ",if account { "on" } else { "off" },
                     " for the account, ",if app { "on" } else { "off" }," for the app\n"));
    let count = SteamAPI_ISteamRemoteStorage_GetFileCount(api);
    var file: u8[>..] = [];
    for i in count as i64 {
        var size: i32 = 0;
        let ptr = SteamAPI_ISteamRemoteStorage_GetFileNameAndSize(api,i as i32,size);
        if !debug_name(ptr,file) { return false; }
        write_stderr(str("PEN_STEAM_DEBUG: cloud holds ",file[..file.len-1]," (",size," bytes)\n"));
    }
    if !account || !app { return false; }
    let probe = "pen-cloud-check.txt\0";
    if SteamAPI_ISteamRemoteStorage_FileExists(api,probe[0]) != 0 {
        write_stderr("PEN_STEAM_DEBUG: leaving existing pen-cloud-check.txt untouched\n");
        return false;
    }
    let payload = str("pen ",PEN_VERSION," checked Steam Cloud\n");
    let n = payload.len as i32;
    if SteamAPI_ISteamRemoteStorage_FileWrite(api,probe[0],payload[0],n) == 0 { return false; }
    var read: u8[>..] = [];
    read.resize(payload.len+1,0);
    let got = SteamAPI_ISteamRemoteStorage_FileRead(api,probe[0],read[0],n+1);
    if SteamAPI_ISteamRemoteStorage_FileDelete(api,probe[0]) == 0 {
        write_stderr("PEN_STEAM_DEBUG: Steam Cloud did not delete pen-cloud-check.txt\n");
        return false;
    }
    if got != n || read[..payload.len] != payload[..] { return false; }
    write_stderr("PEN_STEAM_DEBUG: cloud wrote, read back and deleted pen-cloud-check.txt\n");
    return true;
}

struct SteamDebug {
    started: i64 = 0,
    player: u64 = 0,
    ready: bool = false,
    plan: u8[>..] = [],
}

fn debug_stats(d: SteamDebug&, ptr: u64) {
    if d.player == 0 || d.plan.len == 0 { return; }
    // The 8-byte Steam ID starts at byte 12 on all three platforms.
    // Windows adds trailing padding after the 20 bytes we read.
    var event: u8[20] = [0;20];
    let _ = steam_copy(event[0],ptr,20);
    if binary::u64le(event,12) != d.player { return; }
    let result = binary::u32le(event,8);
    if result == 1 { d.ready = true; }
    else { write_stderr(str("Steam: the player's stats did not arrive: ",result,"\n")); }
}

fn debug_parse(word: const u8[:]) -> bool,i32,f32 {
    let key,value,named = split_once(word,'=');
    if key == "list" || key == "cloud" || key == "reset" || key == "overlay" {
        return !named,0,0.0;
    }
    if !named || value.len == 0 { return false,0,0.0; }
    if key == "unlock" || key == "clear" || key == "show" { return true,0,0.0; }
    let name,number,found = split_once(value,'=');
    if !found || name.len == 0 { return false,0,0.0; }
    if key == "statf" {
        let v,ok = parse_flt(number);
        return ok && is_finite_f32(v as f32),0,v as f32;
    }
    if key == "stat" || key == "add" {
        let v,ok = parse_int(number);
        if ok && v >= -2147483648 && v <= 2147483647 { return true,v as i32,0.0; }
    }
    return false,0,0.0;
}

fn debug_init(d: SteamDebug&, lib: u64) {
    for i in d.plan.len {
        if d.plan[i] == ',' || d.plan[i] == '\n' { d.plan[i] = ' '; }
    }
    // Reject the whole plan before allowing any operation to change data.
    var count = 0;
    for word in split(d.plan,' ') {
        if word.len == 0 { continue; }
        let ok,_,_ = debug_parse(word);
        if !ok {
            write_stderr(str("PEN_STEAM_DEBUG: invalid step ",word,"\n"));
            count = 0;
            break;
        }
        count += 1;
    }
    if count == 0 { d.plan.clear(); return; }
    if steam_symbol(lib,"SteamAPI_SteamUser_v023") && steam_symbol(lib,"SteamAPI_ISteamUser_GetSteamID") {
        let user = SteamAPI_SteamUser_v023();
        if user != 0 { d.player = SteamAPI_ISteamUser_GetSteamID(user); }
    }
    d.started = clock_ns();
    write_stderr("PEN_STEAM_DEBUG: waiting for the player's stats\n");
}

fn debug_step(lib: u64, stats: u64, word: const u8[:]) -> bool {
    let key,value,_ = split_once(word,'=');
    if key == "list" { return debug_achievements(lib,stats); }
    if key == "cloud" { return debug_cloud(lib); }
    if key == "overlay" {
        if !steam_symbol(lib,"SteamAPI_SteamUtils_v010") ||
           !steam_symbol(lib,"SteamAPI_ISteamUtils_IsOverlayEnabled") { return false; }
        let utils = SteamAPI_SteamUtils_v010();
        if utils == 0 || SteamAPI_ISteamUtils_IsOverlayEnabled(utils) == 0 { return false; }
        write_stderr("PEN_STEAM_DEBUG: the overlay is enabled\n");
        return true;
    }
    if key == "reset" {
        if !steam_symbol(lib,"SteamAPI_ISteamUserStats_ResetAllStats") ||
           SteamAPI_ISteamUserStats_ResetAllStats(stats,1) == 0 { return false; }
        write_stderr("PEN_STEAM_DEBUG: reset every stat and achievement\n");
        return true;
    }
    let field,_,_ = split_once(value,'=');
    let name = if key == "unlock" || key == "clear" || key == "show" { value } else { field };
    var bytes: u8[>..] = [];
    bytes.append(name);
    bytes.push(0);
    if key == "unlock" {
        if SteamAPI_ISteamUserStats_SetAchievement(stats,bytes[0]) == 0 { return false; }
        write_stderr(str("PEN_STEAM_DEBUG: unlocked ",name,"\n"));
        return true;
    }
    if key == "clear" {
        if SteamAPI_ISteamUserStats_ClearAchievement(stats,bytes[0]) == 0 { return false; }
        write_stderr(str("PEN_STEAM_DEBUG: cleared ",name,"\n"));
        return true;
    }
    let _,amount,decimal = debug_parse(word);
    var n = amount;
    var f = decimal;
    var floating = key == "statf";
    if key == "show" {
        if SteamAPI_ISteamUserStats_GetStatInt32(stats,bytes[0],n) == 0 {
            if SteamAPI_ISteamUserStats_GetStatFloat(stats,bytes[0],f) == 0 { return false; }
            floating = true;
        }
    } else if floating {
        if SteamAPI_ISteamUserStats_SetStatFloat(stats,bytes[0],f) == 0 { return false; }
    } else {
        if key == "add" {
            if SteamAPI_ISteamUserStats_GetStatInt32(stats,bytes[0],n) == 0 { return false; }
            n = max(-2147483648,min(2147483647,(n as i64)+(amount as i64))) as! i32;
        }
        if SteamAPI_ISteamUserStats_SetStatInt32(stats,bytes[0],n) == 0 { return false; }
    }
    if floating { write_stderr(str("PEN_STEAM_DEBUG: ",name," = ",f,"\n")); }
    else { write_stderr(str("PEN_STEAM_DEBUG: ",name," = ",n,"\n")); }
    return true;
}

fn debug_run(d: SteamDebug&, lib: u64, stats: u64) -> bool,bool {
    if d.plan.len == 0 || (!d.ready && clock_ns()-d.started < 2000000000) { return false,false; }
    var changed = false;
    var urgent = false;
    var steps = 0;
    var failed = 0;
    for word in split(d.plan,' ') {
        if word.len == 0 { continue; }
        steps += 1;
        if !debug_step(lib,stats,word) {
            failed += 1;
            write_stderr(str("PEN_STEAM_DEBUG: Steam refused ",word,"\n"));
            continue;
        }
        let key,_,_ = split_once(word,'=');
        if key == "reset" || key == "unlock" || key == "clear" { urgent = true; }
        if key == "stat" || key == "statf" || key == "add" { changed = true; }
    }
    d.plan.clear();
    write_stderr(str("PEN_STEAM_DEBUG: ",steps," steps, ",failed," failed\n"));
    return changed || urgent,urgent;
}
