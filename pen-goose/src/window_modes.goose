// SDL2 window modes. The host synchronizes the logical size at the next
// frame boundary. Ordinary window drags only change presentation.
import std;
import os;
import binary;
import packets;
import window_wire;

struct SdlDisplayMode {
    format: u32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    refresh: i32 = 0,
    driver: u64 = 0,
}

extern "libSDL2-2.0.so.0" {
    fn SDL_GetCurrentVideoDriver() -> u64;
    fn SDL_strcmp(a: u64, b: const u8&) -> i32;
    fn SDL_GetWindowDisplayIndex(window: u64) -> i32;
    fn SDL_GetDesktopDisplayMode(display: i32, mode: SdlDisplayMode&) -> i32;
    fn SDL_GetNumDisplayModes(display: i32) -> i32;
    fn SDL_GetDisplayMode(display: i32, index: i32, mode: SdlDisplayMode&) -> i32;
    fn SDL_SetWindowDisplayMode(window: u64, mode: const SdlDisplayMode&) -> i32;
    fn SDL_GetWindowSize(window: u64, w: i32&, h: i32&);
    fn SDL_GetWindowFlags(window: u64) -> u32;
    fn SDL_SetWindowFullscreen(window: u64, flags: u32) -> i32;
    fn SDL_SetWindowBordered(window: u64, bordered: i32);
    fn SDL_SetWindowSize(window: u64, w: i32, h: i32);
    fn SDL_SetWindowPosition(window: u64, x: i32, y: i32);
}

struct WindowSize {
    w: i32,
    h: i32,
    fullscreen: bool,
}

// On an unmanaged X11 display SDL can report success and then revert the
// fullscreen request. A borderless window covering that desktop works there.
struct DesktopFallback {
    active: bool = false,
    bordered: bool = true,
    w: i32 = 0,
    h: i32 = 0,
    x: i32 = 0,
    y: i32 = 0,
}

extern "libSDL2-2.0.so.0" {
    fn SDL_GetWindowPosition(window: u64, x: i32&, y: i32&);
}

fn desktop_fullscreen(window: u64, fallback: DesktopFallback&, display: i32, desktop: SdlDisplayMode) -> bool {
    if fallback.active { return true; }
    fallback.bordered = (SDL_GetWindowFlags(window)&16) == 0;
    SDL_GetWindowSize(window,fallback.w,fallback.h);
    SDL_GetWindowPosition(window,fallback.x,fallback.y);
    if SDL_SetWindowFullscreen(window,0x1001) != 0 { return false; }
    if (SDL_GetWindowFlags(window)&1) != 0 { return true; }
    let x11: u8[4] = ['x','1','1',0];
    let driver = SDL_GetCurrentVideoDriver();
    if driver == 0 || SDL_strcmp(driver,x11[0]) != 0 { return false; }
    SDL_SetWindowBordered(window,0);
    SDL_SetWindowSize(window,desktop.width,desktop.height);
    let center = 0x2fff0000 | display;
    SDL_SetWindowPosition(window,center,center);
    var w: i32 = 0;
    var h: i32 = 0;
    SDL_GetWindowSize(window,w,h);
    fallback.active = w == desktop.width && h == desktop.height && (SDL_GetWindowFlags(window)&16) != 0;
    return fallback.active;
}

fn leave_fullscreen(window: u64, fallback: DesktopFallback&) -> bool {
    if (SDL_GetWindowFlags(window)&1) != 0 && SDL_SetWindowFullscreen(window,0) != 0 { return false; }
    if fallback.active {
        SDL_SetWindowBordered(window,if fallback.bordered { 1 } else { 0 });
        SDL_SetWindowSize(window,fallback.w,fallback.h);
        SDL_SetWindowPosition(window,fallback.x,fallback.y);
        fallback.active = false;
    }
    return true;
}

fn toggle_fullscreen(window: u64, fallback: DesktopFallback&) {
    if fallback.active || (SDL_GetWindowFlags(window)&1) != 0 {
        let _ = leave_fullscreen(window,fallback);
    } else {
        let display = SDL_GetWindowDisplayIndex(window);
        var desktop = SdlDisplayMode {};
        if display >= 0 && SDL_GetDesktopDisplayMode(display,desktop) == 0 {
            let _ = desktop_fullscreen(window,fallback,display,desktop);
        }
    }
}

fn display_size(sizes: WindowSize[>..]&, w: i32, h: i32, full: bool) {
    for size,i in sizes {
        if size.w == w && size.h == h {
            if full { sizes[i].fullscreen = true; }
            return;
        }
    }
    if sizes.len < MAX_SERVICE_DATA/3-1 {
        sizes.push(WindowSize {w,h,full});
    }
}

fn display_modes(window: u64, fallback: const DesktopFallback&, display: i32, desktop: SdlDisplayMode,
                 exclusive: bool, out: u8[>..]&) {
    var w: i32 = 0;
    var h: i32 = 0;
    SDL_GetWindowSize(window,w,h);
    let flags = SDL_GetWindowFlags(window);
    let mode: u32 = if fallback.active || (flags & 1) != 0 { 2 } else if (flags & 16) != 0 { 1 } else { 0 };
    var sizes: WindowSize[>..] = [];
    let presets: i32[34] = [800,600, 960,540, 960,640, 1024,768, 1280,720, 1280,800,
        1366,768, 1440,900, 1600,900, 1680,1050, 1920,1080, 1920,1200, 2560,1440,
        2560,1600, 3440,1440, 3840,2160, w,h];
    for i in presets.len/2 {
        let x = presets[2*i];
        let y = presets[2*i+1];
        if x <= desktop.width && y <= desktop.height { display_size(sizes,x,y,false); }
    }
    display_size(sizes,desktop.width,desktop.height,true);
    if exclusive {
        for i in SDL_GetNumDisplayModes(display) {
            var m = SdlDisplayMode {};
            if SDL_GetDisplayMode(display,i as i32,m) == 0 && m.width >= 640 && m.height >= 480 {
                display_size(sizes,m.width,m.height,true);
            }
        }
    }
    sort(sizes) { a,b => a.w < b.w || (a.w == b.w && a.h < b.h) };
    binary::write_u32le(out,SERVICE_STATUS_OK as u32);
    binary::write_u32le(out,mode);
    binary::write_u32le(out,(sizes.len+1) as u32);
    binary::write_u32le(out,w as u32);
    binary::write_u32le(out,h as u32);
    binary::write_u32le(out,0);
    for size in sizes {
        binary::write_u32le(out,size.w as u32);
        binary::write_u32le(out,size.h as u32);
        binary::write_u32le(out,if size.fullscreen { 1 } else { 0 });
    }
}

fn apply_display(window: u64, fallback: DesktopFallback&, display: i32, desktop: SdlDisplayMode, exclusive: bool,
                 mode: u32, w: i32, h: i32) -> bool {
    if w < 1 || h < 1 || w > 8192 || h > 8192 { return false; }
    if mode < 2 {
        if w < 320 || h < 240 || w > desktop.width || h > desktop.height { return false; }
        if !leave_fullscreen(window,fallback) { return false; }
        SDL_SetWindowBordered(window,if mode == 0 { 1 } else { 0 });
        SDL_SetWindowSize(window,w,h);
        if mode == 1 {
            let center = 0x2fff0000 | display;
            SDL_SetWindowPosition(window,center,center);
        }
        return true;
    }
    if mode != 2 { return false; }
    // SDL normally picks the closest exclusive mode. Insist on an exact
    // match before touching the window and prefer the highest refresh rate.
    let native_size = w == desktop.width && h == desktop.height;
    if exclusive && (!native_size || SDL_GetNumDisplayModes(display) > 1) {
        var best = SdlDisplayMode {};
        for i in SDL_GetNumDisplayModes(display) {
            var m = SdlDisplayMode {};
            if SDL_GetDisplayMode(display,i as i32,m) == 0 && m.width == w && m.height == h &&
               (best.width == 0 || m.refresh > best.refresh) { best = m; }
        }
        if best.width != 0 && SDL_SetWindowDisplayMode(window,best) == 0 &&
           SDL_SetWindowFullscreen(window,1) == 0 && (SDL_GetWindowFlags(window)&1) != 0 {
            fallback.active = false;
            return true;
        }
    }
    // Wayland compositors choose the monitor's mode.
    return native_size && desktop_fullscreen(window,fallback,display,desktop);
}

fn display_request(window: u64, fallback: DesktopFallback&, kind: u32, bytes: u8[>..]&) -> bool {
    let apply = kind == WINDOW_DISPLAY_APPLY;
    if apply && !read_exact(bytes,12) { return false; }
    let display = SDL_GetWindowDisplayIndex(window);
    var desktop = SdlDisplayMode {};
    var status = SERVICE_STATUS_UNAVAILABLE;
    var mode: u32 = 0;
    var out: u8[>..] = [];
    if display >= 0 && SDL_GetDesktopDisplayMode(display,desktop) == 0 {
        let driver = SDL_GetCurrentVideoDriver();
        let wayland: u8[8] = ['w','a','y','l','a','n','d',0];
        let exclusive = driver != 0 && SDL_strcmp(driver,wayland[0]) != 0;
        if apply {
            let requested = binary::u32le(bytes,0);
            let w = binary::u32le(bytes,4) as! i32;
            let h = binary::u32le(bytes,8) as! i32;
            status = SERVICE_STATUS_FAILED;
            if apply_display(window,fallback,display,desktop,exclusive,requested,w,h) {
                status = SERVICE_STATUS_OK;
                mode = requested;
            }
        } else { display_modes(window,fallback,display,desktop,exclusive,out); }
    }
    if out.len == 0 {
        binary::write_u32le(out,status as u32);
        binary::write_u32le(out,mode);
        binary::write_u32le(out,0);
    }
    write_stdout(out);
    flush_stdout();
    return true;
}

fn logical_viewport(window: u64, w: i32, h: i32) -> f64, f64, f64, f64 {
    var win_w: i32 = w;
    var win_h: i32 = h;
    SDL_GetWindowSize(window,win_w,win_h);
    if win_w <= 0 || win_h <= 0 || (win_w == w && win_h == h) {
        return 0.0, 0.0, w as f64, h as f64;
    }
    let sx = (win_w as f64)/(w as f64);
    let sy = (win_h as f64)/(h as f64);
    let sc = min(sx,sy);
    let vw = (w as f64)*sc;
    let vh = (h as f64)*sc;
    return ((win_w as f64)-vw)*0.5, ((win_h as f64)-vh)*0.5, vw, vh;
}
