import native_library;
// Steam Workshop. The SDK may keep reading an upload until
// its submit callback. Every in-flight upload owns a private directory.
import std;
import os;
import binary;
import packets;
import protocol;
import window_wire;
import steam_native;

extern "libc.so.6" {
    fn workshop_name(text: const u8&, c: i32) -> u64 = "strchr";
    fn workshop_tag(out: u64&, item: const u64&, n: u64) -> u64 = "memcpy";
}

struct SteamTags { strings: u64, count: i32 }

extern "libsteam_api.so" {
    fn SteamAPI_SteamUGC_v021() -> u64;
    fn SteamAPI_SteamUtils_v010() -> u64;
    fn SteamAPI_ISteamUtils_GetAppID(utils: u64) -> u32;
    fn SteamAPI_ISteamUGC_GetNumSubscribedItems(ugc: u64, disabled: u8) -> u32;
    fn SteamAPI_ISteamUGC_GetSubscribedItems(ugc: u64, items: u64&, count: u32, disabled: u8) -> u32;
    fn SteamAPI_ISteamUGC_GetItemState(ugc: u64, item: u64) -> u32;
    fn SteamAPI_ISteamUGC_GetItemInstallInfo(ugc: u64, item: u64, size: u64&, path: u8&, cap: u32, stamp: u32&) -> u8;
    fn SteamAPI_ISteamUGC_DownloadItem(ugc: u64, item: u64, priority: u8) -> u8;
    fn SteamAPI_ISteamUGC_SubscribeItem(ugc: u64, item: u64) -> u64;
    fn SteamAPI_ISteamUGC_UnsubscribeItem(ugc: u64, item: u64) -> u64;
    fn SteamAPI_ISteamUGC_CreateItem(ugc: u64, app: u32, kind: i32) -> u64;
    fn SteamAPI_ISteamUGC_StartItemUpdate(ugc: u64, app: u32, item: u64) -> u64;
    fn SteamAPI_ISteamUGC_SetItemTitle(ugc: u64, update: u64, title: const u8&) -> u8;
    fn SteamAPI_ISteamUGC_SetItemContent(ugc: u64, update: u64, directory: const u8&) -> u8;
    fn SteamAPI_ISteamUGC_SetItemVisibility(ugc: u64, update: u64, visibility: i32) -> u8;
    fn SteamAPI_ISteamUGC_SetItemTags(ugc: u64, update: u64, tags: const SteamTags&, admin: u8) -> u8;
    fn SteamAPI_ISteamUGC_SubmitItemUpdate(ugc: u64, update: u64, note: u64) -> u64;
    fn SteamAPI_ManualDispatch_GetAPICallResult(pipe: i32, call: u64, data: u8&, size: i32, expected: i32, failed: u8&) -> u8;
}

const WORKSHOP_SUBSCRIBED: i32 = 1313;
const WORKSHOP_UNSUBSCRIBED: i32 = 1315;
const WORKSHOP_CREATED: i32 = 3403;
const WORKSHOP_SUBMITTED: i32 = 3404;

struct WorkshopJob {
    epoch: u32 = 0,
    request: u32 = 0,
    call: u64 = 0,
    callback: i32 = 0,
    item: u64 = 0,
    visibility: i32 = 0,
    title: u8[513] = [0;513],
    directory: u8[4096] = [0;4096],
    length: i64 = 0,
}

root struct Workshop {
    api: u64 = 0,
    app: u32 = 0,
    jobs: WorkshopJob[>..] = [],
    replies: u8[>..] = [],
    completed: u32 = 0,
}

fn workshop_supported(lib: u64) -> bool {
    return steam_symbol(lib,"SteamAPI_SteamUGC_v021") &&
           steam_symbol(lib,"SteamAPI_SteamUtils_v010") &&
           steam_symbol(lib,"SteamAPI_ISteamUtils_GetAppID") &&
           steam_symbol(lib,"SteamAPI_ISteamUGC_GetNumSubscribedItems") &&
           steam_symbol(lib,"SteamAPI_ISteamUGC_GetSubscribedItems") &&
           steam_symbol(lib,"SteamAPI_ISteamUGC_GetItemState") &&
           steam_symbol(lib,"SteamAPI_ISteamUGC_GetItemInstallInfo") &&
           steam_symbol(lib,"SteamAPI_ISteamUGC_DownloadItem") &&
           steam_symbol(lib,"SteamAPI_ISteamUGC_SubscribeItem") &&
           steam_symbol(lib,"SteamAPI_ISteamUGC_UnsubscribeItem") &&
           steam_symbol(lib,"SteamAPI_ISteamUGC_CreateItem") &&
           steam_symbol(lib,"SteamAPI_ISteamUGC_StartItemUpdate") &&
           steam_symbol(lib,"SteamAPI_ISteamUGC_SetItemTitle") &&
           steam_symbol(lib,"SteamAPI_ISteamUGC_SetItemContent") &&
           steam_symbol(lib,"SteamAPI_ISteamUGC_SetItemVisibility") &&
           steam_symbol(lib,"SteamAPI_ISteamUGC_SetItemTags") &&
           steam_symbol(lib,"SteamAPI_ISteamUGC_SubmitItemUpdate") &&
           steam_symbol(lib,"SteamAPI_ManualDispatch_GetAPICallResult");
}

fn workshop_init(w: Workshop&, lib: u64) {
    if !workshop_supported(lib) { return; }
    let utils = SteamAPI_SteamUtils_v010();
    if utils == 0 { return; }
    w.app = SteamAPI_ISteamUtils_GetAppID(utils);
    if w.app != 0 && w.app != 480 { w.api = SteamAPI_SteamUGC_v021(); }
}

fn workshop_id(text: const f32[:]) -> u64,bool {
    var id: u64 = 0;
    var digits = false;
    var trailing = false;
    for c in text {
        if workshop_space(c) {
            if digits { trailing = true; }
            continue;
        }
        let ch,valid = whole_nonneg(c);
        if !valid || ch < 48 || ch > 57 || trailing { return 0,false; }
        let digit = (ch-48) as u64;
        if id > (0xffff_ffff_ffff_ffff - digit)/10 { return 0,false; }
        id = id*10 + digit;
        digits = true;
    }
    return id,digits;
}

fn workshop_space(c: f32) -> bool {
    return (c >= 9 && c <= 13) || c == 32 || c == 133 || c == 160 || c == 0x1680 ||
           (c >= 0x2000 && c <= 0x200a) || c == 0x2028 || c == 0x2029 ||
           c == 0x202f || c == 0x205f || c == 0x3000;
}

// A publish request takes either a title or a decimal id, newline and title.
fn workshop_title(job: WorkshopJob&, text: const f32[:], update: bool) -> bool {
    var start: i64 = 0;
    if update {
        while start < text.len && text[start] != 10 { start += 1; }
        if start == text.len { return false; }
        let item,ok = workshop_id(text[..start]);
        if !ok { return false; }
        job.item = item;
        start += 1;
    }
    var clean: f32[>..] = [];
    var end: i64 = 0;
    for ch in text[start..] {
        if ch == 0 || (clean.len == 0 && workshop_space(ch)) { continue; }
        clean.push(ch);
        if !workshop_space(ch) { end = clean.len; }
    }
    if end == 0 || end > 128 { return false; }
    var title: u8[>..] = [];
    codepoints_to_utf8(clean[..end],title);
    for i in title.len { job.title[i] = title[i]; }
    return true;
}

fn workshop_cleanup(job: const WorkshopJob&) {
    if job.length == 0 { return; }
    let path = job.directory[..job.length];
    let _ = delete_file(str(path,"/main.scene"));
    let _ = delete_dir(path);
}

fn workshop_stage(job: WorkshopJob&, data: const u8[:]) -> bool {
    job.length = workshop_temp(job.directory[..]);
    if job.length == 0 { return false; }
    if !write_file(str(job.directory[..job.length],"/main.scene"),data) {
        workshop_cleanup(job);
        return false;
    }
    return true;
}

fn workshop_submit(w: Workshop&, job: WorkshopJob&) -> bool {
    let handle = SteamAPI_ISteamUGC_StartItemUpdate(w.api,w.app,job.item);
    if handle == 0xffff_ffff_ffff_ffff { return false; }
    // SteamParamStringArray_t contains a pointer to an array of C strings.
    let tag = "scene\0";
    let name = workshop_name(tag[0],'s');
    var slot: u64 = 0;
    let tags = SteamTags { strings: workshop_tag(slot,name,8), count: 1 };
    if SteamAPI_ISteamUGC_SetItemTitle(w.api,handle,job.title[0]) == 0 ||
       SteamAPI_ISteamUGC_SetItemVisibility(w.api,handle,job.visibility) == 0 ||
       SteamAPI_ISteamUGC_SetItemContent(w.api,handle,job.directory[0]) == 0 ||
       SteamAPI_ISteamUGC_SetItemTags(w.api,handle,tags,0) == 0 { return false; }
    job.callback = WORKSHOP_SUBMITTED;
    job.call = SteamAPI_ISteamUGC_SubmitItemUpdate(w.api,handle,0);
    return job.call != 0;
}

fn workshop_installed(w: Workshop&, item: u64, folder: u8[:]) -> i64 {
    var size: u64 = 0;
    var stamp: u32 = 0;
    if (SteamAPI_ISteamUGC_GetItemState(w.api,item)&4) == 0 ||
       SteamAPI_ISteamUGC_GetItemInstallInfo(w.api,item,size,folder[0],folder.len as u32,stamp) == 0 {
        let _ = SteamAPI_ISteamUGC_DownloadItem(w.api,item,1);
        return 0;
    }
    for i in folder.len { if folder[i] == 0 { return i; } }
    return 0;
}

fn workshop_items(w: Workshop&, out: u8[>..]&) -> i64,f32 {
    let count = SteamAPI_ISteamUGC_GetNumSubscribedItems(w.api,0);
    if count == 0 { return SERVICE_STATUS_OK,0.0; }
    var items: u64[>..] = [];
    items.resize(min(count as i64,MAX_SERVICE_DATA),0);
    let n = SteamAPI_ISteamUGC_GetSubscribedItems(w.api,items[0],items.len as u32,0);
    var installed: i64 = 0;
    var folder: u8[4096] = [0;4096];
    for i in min(items.len,n as i64) {
        if workshop_installed(w,items[i],folder) == 0 { continue; }
        let id = str(items[i]);
        if out.len+id.len+(if installed == 0 { 0 } else { 1 }) > MAX_SERVICE_DATA { break; }
        if installed != 0 { out.push(32); }
        out.append(id);
        installed += 1;
    }
    return SERVICE_STATUS_OK,installed as f32;
}

fn workshop_request(w: Workshop&, job: WorkshopJob&, op: i64, a: f32, b: f32, text: const f32[:],
                    out: u8[>..]&, scene: u8[>..]&) -> i64,f32 {
    if w.api == 0 { return SERVICE_STATUS_UNAVAILABLE,0.0; }
    if op == STEAM_OP_WORKSHOP_ITEMS { return workshop_items(w,out); }
    if op != STEAM_OP_WORKSHOP_PUBLISH {
        let item,valid = workshop_id(text);
        if !valid { return SERVICE_STATUS_FAILED,0.0; }
        job.item = item;
    }
    if op == STEAM_OP_WORKSHOP_USE {
        var folder: u8[4096] = [0;4096];
        let n = workshop_installed(w,job.item,folder);
        if n == 0 { return SERVICE_STATUS_FAILED,0.0; }
        let got = read_file(str(folder[..n],"/main.scene"),0,WORKSHOP_SCENE_LIMIT+1,scene);
        if got <= 0 || got > WORKSHOP_SCENE_LIMIT { scene.clear(); return SERVICE_STATUS_FAILED,0.0; }
        out.append(str(job.item));
        return SERVICE_STATUS_OK,0.0;
    }
    if w.jobs.len+(w.completed as i64) >= WORKSHOP_QUEUE_LIMIT { return SERVICE_STATUS_UNAVAILABLE,0.0; }
    if op == STEAM_OP_WORKSHOP_SUBSCRIBE {
        job.callback = WORKSHOP_SUBSCRIBED;
        job.call = SteamAPI_ISteamUGC_SubscribeItem(w.api,job.item);
    } else if op == STEAM_OP_WORKSHOP_UNSUBSCRIBE {
        job.callback = WORKSHOP_UNSUBSCRIBED;
        job.call = SteamAPI_ISteamUGC_UnsubscribeItem(w.api,job.item);
    } else if op == STEAM_OP_WORKSHOP_PUBLISH {
        let visibility,ok = whole_nonneg(a);
        if !ok || visibility > 3 || scene.len == 0 || !workshop_title(job,text,b == 1) ||
           !workshop_stage(job,scene) { return SERVICE_STATUS_FAILED,0.0; }
        job.visibility = visibility as i32;
        if b == 1 {
            if !workshop_submit(w,job) { workshop_cleanup(job); return SERVICE_STATUS_FAILED,0.0; }
        } else {
            job.callback = WORKSHOP_CREATED;
            job.call = SteamAPI_ISteamUGC_CreateItem(w.api,w.app,0);
        }
    } else { return SERVICE_STATUS_UNKNOWN,0.0; }
    if job.call == 0 { workshop_cleanup(job); return SERVICE_STATUS_FAILED,0.0; }
    w.jobs.push(job);
    return WORKSHOP_DEFERRED,0.0;
}

// SteamAPICallCompleted_t is valid until the surrounding dispatch frees
// the message. Fetch each typed payload while the SDK still owns it.
fn workshop_callback(w: Workshop&, pipe: i32, address: u64) {
    var msg: u8[16] = [0;16];
    let _ = steam_copy(msg[0],address,16);
    let call = binary::u64le(msg,0);
    for i in w.jobs.len {
        if w.jobs[i].call != call { continue; }
        var job = w.jobs[i];
        let kind = job.callback;
        // Creation and subscription callbacks contain a 64-bit item
        // after a 32-bit result. Submission has an extra flag before
        // the item and uses offset eight on every supported desktop.
        let size: i32 = if kind == WORKSHOP_CREATED { WORKSHOP_CREATE_SIZE }
                        else if kind == WORKSHOP_SUBMITTED { 16 }
                        else { WORKSHOP_SUBSCRIPTION_SIZE };
        var failed: u8 = 0;
        var data: u8[24] = [0;24];
        var ok = binary::u32le(msg,8) == (kind as u32) && binary::u32le(msg,12) == (size as u32) &&
                 SteamAPI_ManualDispatch_GetAPICallResult(pipe,call,data[0],size,kind,failed) != 0 &&
                 failed == 0 && binary::u32le(data,0) == 1;
        if ok && kind == WORKSHOP_CREATED {
            job.item = binary::u64le(data,WORKSHOP_ITEM_OFFSET);
            if workshop_submit(w,job) { w.jobs[i] = job; return; }
            ok = false;
        }
        let sent = ok && kind == WORKSHOP_SUBMITTED;
        var text: u8[>..] = [];
        if sent { text.append(str(binary::u64le(data,8))); }
        binary::write_u32le(w.replies,job.epoch);
        binary::write_u32le(w.replies,job.request);
        binary::write_u32le(w.replies,if ok { SERVICE_STATUS_OK as u32 } else { SERVICE_STATUS_FAILED as u32 });
        binary::write_u32le(w.replies,if sent && data[4] != 0 { 1 } else { 0 });
        binary::write_u32le(w.replies,text.len as u32);
        w.replies.append(text);
        w.completed += 1;
        workshop_cleanup(job);
        w.jobs[i] = w.jobs[w.jobs.len-1];
        w.jobs.pop();
        return;
    }
}

fn workshop_replies(w: Workshop&) {
    send_word(w.completed);
    if w.completed > 0 {
        write_stdout(w.replies);
        flush_stdout();
        w.replies.clear();
        w.completed = 0;
    }
}
